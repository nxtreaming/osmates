import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// The distribution spec's endpoints and Docker's token authentication, against a registry in the test process
// (ADR-0186).
@Suite(.timeLimit(.minutes(1))) struct OCIRegistryClientTests {
    let registries = OCIRegistries(configuration: FakeOCIRegistry.configuration, backoff: .zero)

    func repository(_ fake: FakeOCIRegistry, _ credential: RegistryCredential? = nil) -> any ImageRegistry {
        registries.repository(fake.reference("acme/base"), credential: credential)
    }

    static func manifest(over blobs: [Data]) throws -> Data {
        let config = Data("{}".utf8)
        return try OCIManifest(
            artifactType: MachineImageFormat.artifactType,
            config: OCIDescriptor(
                mediaType: MachineImageFormat.configMediaType, digest: OCIDigest.of(config),
                size: UInt64(config.count)),
            layers: blobs.map {
                OCIDescriptor(
                    mediaType: MachineImageFormat.chunkMediaType, digest: OCIDigest.of($0), size: UInt64($0.count))
            }
        ).encoded()
    }

    @Test func pushesAndPullsBlobsAndAManifest() async throws {
        let fake = FakeOCIRegistry()
        let registry = repository(fake)
        let blob = Data("chunk of a disk".utf8)
        let digest = OCIDigest.of(blob)

        #expect(try await !registry.hasBlob(digest))
        try await registry.upload(blob, digest: digest)
        try await registry.upload(Data("{}".utf8), digest: OCIDigest.of(Data("{}".utf8)))
        #expect(try await registry.hasBlob(digest))
        #expect(fake.blob(digest, in: "acme/base") == blob)

        let manifest = try Self.manifest(over: [blob])
        try await registry.putManifest(manifest, mediaType: OCIMediaType.imageManifest, tag: "1.0")
        let fetched = try await registry.manifest("1.0", limit: MachineImageFormat.largestManifest)
        #expect(fetched.data == manifest)
        #expect(fetched.mediaType == OCIMediaType.imageManifest)
        #expect(fetched.digest == OCIDigest.of(manifest))
        #expect(try await registry.manifest(fetched.digest.description, limit: 1 << 20).data == manifest)
        #expect(try await registry.blob(digest, size: UInt64(blob.count)) == blob)

        let methods = fake.requests.map { "\($0.method) \($0.path)" }
        #expect(methods.contains("POST /v2/acme/base/blobs/uploads/"))
        #expect(methods.contains { $0.hasPrefix("PUT /v2/acme/base/blobs/uploads/") })
        #expect(methods.contains("PUT /v2/acme/base/manifests/1.0"))
    }

    @Test func aMissingManifestOrBlobSaysWhich() async throws {
        let fake = FakeOCIRegistry()
        let registry = repository(fake)
        let digest = OCIDigest.of(Data("x".utf8))
        await #expect(throws: ServiceError.imageTransfer(.notFound(reference: fake.reference("acme/base").description)))
        {
            _ = try await registry.manifest("latest", limit: 1 << 20)
        }
        await #expect(
            throws: ServiceError.imageTransfer(
                .blobMissing(reference: fake.reference("acme/base").description, digest: digest.description))
        ) {
            _ = try await registry.blob(digest, size: 1)
        }
    }

    @Test func aBlobOfAnotherSizeIsRefused() async throws {
        let fake = FakeOCIRegistry()
        let blob = Data(repeating: 7, count: 100)
        fake.putBlob(blob, in: "acme/base")
        let registry = repository(fake)
        await #expect(throws: ServiceError.self) { _ = try await registry.blob(OCIDigest.of(blob), size: 99) }
        await #expect(throws: ServiceError.self) { _ = try await registry.blob(OCIDigest.of(blob), size: 101) }
    }

    @Test func takesABearerTokenWithTheDockerLogin() async throws {
        let fake = FakeOCIRegistry(access: .bearer(user: "dat", password: "s3cret"))
        let registry = repository(fake, RegistryCredential(username: "dat", secret: "s3cret"))
        let blob = Data("bytes".utf8)

        try await registry.upload(blob, digest: OCIDigest.of(blob))
        #expect(try await registry.blob(OCIDigest.of(blob), size: 5) == blob)

        let tokens = fake.requests.filter { $0.path == "/token" }
        #expect(tokens.allSatisfy { $0.authorization == "Basic " + Data("dat:s3cret".utf8).base64EncodedString() })
        let registryCalls = fake.requests.filter { $0.path.hasPrefix("/v2/") && $0.authorization != nil }
        #expect(registryCalls.allSatisfy { $0.authorization?.hasPrefix("Bearer token-") == true })
        #expect(!registryCalls.isEmpty)
    }

    @Test func anIdentityTokenGoesAsARefreshToken() async throws {
        let fake = FakeOCIRegistry(access: .bearer(user: RegistryCredential.identityTokenUser, password: "refresh-1"))
        let registry = repository(
            fake, RegistryCredential(username: RegistryCredential.identityTokenUser, secret: "refresh-1"))
        let blob = Data("bytes".utf8)
        try await registry.upload(blob, digest: OCIDigest.of(blob))
        #expect(fake.requests.contains { $0.path == "/token" && $0.method == "POST" && $0.authorization == nil })
    }

    @Test func aWrongLoginIsUnauthorized() async throws {
        let fake = FakeOCIRegistry(access: .bearer(user: "dat", password: "s3cret"))
        let wrong = repository(fake, RegistryCredential(username: "dat", secret: "nope"))
        await #expect(throws: ServiceError.imageTransfer(.unauthorized(registry: fake.host, hadCredential: true))) {
            _ = try await wrong.hasBlob(OCIDigest.of(Data()))
        }
        let none = repository(fake)
        await #expect(throws: ServiceError.imageTransfer(.unauthorized(registry: fake.host, hadCredential: false))) {
            _ = try await none.hasBlob(OCIDigest.of(Data()))
        }
    }

    @Test func answersBasicWithTheLogin() async throws {
        let fake = FakeOCIRegistry(access: .basic(user: "dat", password: "s3cret"))
        let registry = repository(fake, RegistryCredential(username: "dat", secret: "s3cret"))
        let blob = Data("bytes".utf8)
        try await registry.upload(blob, digest: OCIDigest.of(blob))
        #expect(try await registry.hasBlob(OCIDigest.of(blob)))
    }

    @Test func triesAgainAfterTheRegistryFails() async throws {
        let fake = FakeOCIRegistry()
        let blob = Data("bytes".utf8)
        fake.putBlob(blob, in: "acme/base")
        fake.failNext([503, 502])
        #expect(try await repository(fake).blob(OCIDigest.of(blob), size: 5) == blob)

        fake.failNext([500, 503])
        let other = Data("other".utf8)
        try await repository(fake).upload(other, digest: OCIDigest.of(other))
        #expect(fake.blob(OCIDigest.of(other), in: "acme/base") == other)

        fake.failNext(Array(repeating: 503, count: OCIRegistryClient.attempts))
        await #expect(
            throws: ServiceError.imageTransfer(
                .registryFailed(
                    registry: fake.host, status: 503, message: "UNAVAILABLE: the fake registry was told to fail"))
        ) {
            _ = try await repository(fake).hasBlob(OCIDigest.of(blob))
        }
    }

    @Test func aDigestTheUploadDoesNotMatchIsTheRegistrysRefusal() async throws {
        let fake = FakeOCIRegistry()
        await #expect(
            throws: ServiceError.imageTransfer(
                .registryFailed(
                    registry: fake.host, status: 400,
                    message: "DIGEST_INVALID: provided digest did not match uploaded content"))
        ) {
            try await repository(fake).upload(Data("a".utf8), digest: OCIDigest.of(Data("b".utf8)))
        }
    }

    // A blob server elsewhere never gets the registry's token.
    @Test func aRedirectToAnotherHostDropsTheAuthorization() async throws {
        let fake = FakeOCIRegistry(access: .bearer(user: "dat", password: "s3cret"))
        let storage = FakeOCIRegistry()
        let blob = Data("bytes".utf8)
        fake.putBlob(blob, in: "acme/base")
        storage.putBlob(blob, in: "acme/base")
        fake.redirectBlobs(to: storage.host)

        let registry = repository(fake, RegistryCredential(username: "dat", secret: "s3cret"))
        #expect(try await registry.blob(OCIDigest.of(blob), size: 5) == blob)
        #expect(!storage.requests.isEmpty)
        #expect(storage.requests.allSatisfy { $0.authorization == nil })
    }

    @Test func readsAChallengesParameters() {
        let challenges = OCIRegistryClient.challenges(
            in:
                #"Bearer realm="https://auth.example.com/token",service="registry.example.com",scope="repository:a/b:pull,push", Basic realm="x\"y""#
        )
        #expect(challenges.map(\.scheme) == ["bearer", "basic"])
        #expect(challenges.first?.parameters["realm"] == "https://auth.example.com/token")
        #expect(challenges.first?.parameters["scope"] == "repository:a/b:pull,push")
        #expect(challenges.last?.parameters["realm"] == "x\"y")
    }

    @Test func readsTheSpecsErrorBody() {
        let body = Data(#"{"errors":[{"code":"MANIFEST_UNKNOWN","message":"manifest unknown","detail":{}}]}"#.utf8)
        #expect(OCIRegistryClient.message(in: body) == "MANIFEST_UNKNOWN: manifest unknown")
        #expect(OCIRegistryClient.message(in: Data("<html>".utf8)).isEmpty)
    }
}
