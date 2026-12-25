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
        let fake = FakeOCIRegistry(access: .bearer(user: "me", password: "s3cret"))
        let registry = repository(fake, RegistryCredential(username: "me", secret: "s3cret"))
        let blob = Data("bytes".utf8)

        try await registry.upload(blob, digest: OCIDigest.of(blob))
        #expect(try await registry.blob(OCIDigest.of(blob), size: 5) == blob)

        let tokens = fake.requests.filter { $0.path == "/token" }
        #expect(tokens.allSatisfy { $0.authorization == "Basic " + Data("me:s3cret".utf8).base64EncodedString() })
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

    // A remote registry can't have this Mac ask one of its own services for a token, or send a chunk to one (ADR-0186
    // point 5).
    @Test func aRemoteRegistryNamesNoPlainServiceOnThisMac() async throws {
        let login = RegistryCredential(username: "me", secret: "s3cret")
        let blob = Data("bytes".utf8)
        let fake = FakeOCIRegistry(access: .bearer(user: "me", password: "s3cret"))
        fake.moveTokenServer(to: "127.77.0.1", scheme: "http")
        await #expect(
            throws: ServiceError.imageTransfer(.insecure(registry: fake.host, url: "http://127.77.0.1/token"))
        ) {
            _ = try await repository(fake, login).hasBlob(OCIDigest.of(blob))
        }
        #expect(!fake.requests.contains { $0.host == "127.77.0.1" })

        let open = FakeOCIRegistry()
        open.moveUploads(to: "http://127.77.0.2")
        await #expect {
            try await repository(open).upload(blob, digest: OCIDigest.of(blob))
        } throws: { error in
            if case ServiceError.imageTransfer(.insecure(open.host, _)) = error { true } else { false }
        }
        #expect(!open.requests.contains { $0.host == "127.77.0.2" })
    }

    @Test func aRegistryOnThisMacNamesItsOwnServices() async throws {
        let blob = Data("bytes".utf8)
        let fake = FakeOCIRegistry(access: .bearer(user: "me", password: "s3cret"), host: "127.77.0.3")
        fake.moveTokenServer(to: "127.77.0.4", scheme: "http")
        let registry = repository(fake, RegistryCredential(username: "me", secret: "s3cret"))
        #expect(try await !registry.hasBlob(OCIDigest.of(blob)))
        #expect(fake.requests.contains { $0.host == "127.77.0.4" })

        let open = FakeOCIRegistry(host: "127.77.0.5")
        open.moveUploads(to: "http://127.77.0.6")
        try await repository(open).upload(blob, digest: OCIDigest.of(blob))
        #expect(open.requests.contains { $0.host == "127.77.0.6" })
    }

    // The identity token is in the body, which a 307 sends again.
    @Test func anIdentityTokenStaysWithItsTokenServer() async throws {
        let token = RegistryCredential(username: RegistryCredential.identityTokenUser, secret: "refresh-1")
        let fake = FakeOCIRegistry(access: .bearer(user: token.username, password: token.secret))
        let other = FakeOCIRegistry(access: .bearer(user: token.username, password: token.secret))
        fake.redirectTokens(to: other.host)
        await #expect(
            throws: ServiceError.imageTransfer(
                .registryFailed(registry: fake.host, status: 307, message: "it redirects the sign-in to another host"))
        ) {
            _ = try await repository(fake, token).hasBlob(OCIDigest.of(Data()))
        }
        #expect(other.requests.isEmpty)
    }

    @Test func aWrongLoginIsUnauthorized() async throws {
        let fake = FakeOCIRegistry(access: .bearer(user: "me", password: "s3cret"))
        let wrong = repository(fake, RegistryCredential(username: "me", secret: "nope"))
        await #expect(throws: ServiceError.imageTransfer(.unauthorized(registry: fake.host, hadCredential: true))) {
            _ = try await wrong.hasBlob(OCIDigest.of(Data()))
        }
        let none = repository(fake)
        await #expect(throws: ServiceError.imageTransfer(.unauthorized(registry: fake.host, hadCredential: false))) {
            _ = try await none.hasBlob(OCIDigest.of(Data()))
        }
    }

    @Test func answersBasicWithTheLogin() async throws {
        let fake = FakeOCIRegistry(access: .basic(user: "me", password: "s3cret"))
        let registry = repository(fake, RegistryCredential(username: "me", secret: "s3cret"))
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
        let fake = FakeOCIRegistry(access: .bearer(user: "me", password: "s3cret"))
        let storage = FakeOCIRegistry()
        let blob = Data("bytes".utf8)
        fake.putBlob(blob, in: "acme/base")
        storage.putBlob(blob, in: "acme/base")
        fake.redirectBlobs(to: storage.host)

        let registry = repository(fake, RegistryCredential(username: "me", secret: "s3cret"))
        #expect(try await registry.blob(OCIDigest.of(blob), size: 5) == blob)
        #expect(!storage.requests.isEmpty)
        #expect(storage.requests.allSatisfy { $0.authorization == nil })
    }

    static let logins = [
        RegistryCredential(username: "me", secret: "s3cret"),
        RegistryCredential(username: RegistryCredential.identityTokenUser, secret: "refresh-1"),
    ]

    @Test(arguments: logins) func takesATokenFromTheTokenServerTheRegistryNames(_ login: RegistryCredential)
        async throws
    {
        let fake = FakeOCIRegistry(access: .bearer(user: login.username, password: login.secret))
        let auth = "auth-" + fake.host
        fake.moveTokenServer(to: auth)
        let registry = repository(fake, login)
        let blob = Data("bytes".utf8)

        try await registry.upload(blob, digest: OCIDigest.of(blob))
        #expect(try await registry.blob(OCIDigest.of(blob), size: 5) == blob)
        let tokens = fake.requests.filter { $0.path == "/token" }
        #expect(!tokens.isEmpty)
        #expect(tokens.allSatisfy { $0.host == auth })
    }

    // A host the registry redirects to may refuse, but neither it nor the realm it names gets the login.
    @Test(arguments: logins) func aChallengeFromAnotherHostIsARefusal(_ login: RegistryCredential) async throws {
        let fake = FakeOCIRegistry(access: .bearer(user: login.username, password: login.secret))
        let storage = FakeOCIRegistry(access: .bearer(user: "them", password: "theirs"))
        storage.moveTokenServer(to: "auth-" + storage.host)
        let blob = Data("bytes".utf8)
        fake.putBlob(blob, in: "acme/base")
        fake.redirectBlobs(to: storage.host)

        let registry = repository(fake, login)
        #expect(try await registry.hasBlob(OCIDigest.of(blob)))
        await #expect(throws: ServiceError.imageTransfer(.unauthorized(registry: fake.host, hadCredential: true))) {
            _ = try await registry.blob(OCIDigest.of(blob), size: 5)
        }
        #expect(!storage.requests.isEmpty)
        #expect(storage.requests.allSatisfy { $0.authorization == nil && $0.path != "/token" })
    }

    @Test func basicGoesOnlyToTheRegistry() async throws {
        let login = RegistryCredential(username: "me", secret: "s3cret")
        let basic = "Basic " + Data("me:s3cret".utf8).base64EncodedString()
        let blob = Data("bytes".utf8)

        let fake = FakeOCIRegistry(access: .basic(user: "me", password: "s3cret"))
        let storage = FakeOCIRegistry()
        fake.putBlob(blob, in: "acme/base")
        storage.putBlob(blob, in: "acme/base")
        fake.redirectBlobs(to: storage.host)
        #expect(try await repository(fake, login).blob(OCIDigest.of(blob), size: 5) == blob)
        #expect(fake.requests.contains { $0.authorization == basic })
        #expect(storage.requests.allSatisfy { $0.authorization == nil })

        let open = FakeOCIRegistry()
        let asking = FakeOCIRegistry(access: .basic(user: "me", password: "s3cret"))
        open.putBlob(blob, in: "acme/base")
        open.redirectBlobs(to: asking.host)
        await #expect(throws: ServiceError.imageTransfer(.unauthorized(registry: open.host, hadCredential: true))) {
            _ = try await repository(open, login).blob(OCIDigest.of(blob), size: 5)
        }
        #expect(!asking.requests.isEmpty)
        #expect((open.requests + asking.requests).allSatisfy { $0.authorization == nil })
    }

    // MARK: - The referrers tag schema (ADR-0197)

    // cosign 3.0.3's tag schema index and the manifest its entry names, byte for byte, from a registry without the API.
    static let cosignIndex =
        #"{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","size":879,"digest":"sha256:957c968cd5cc793d17a63812a322104ec960ab45d6ed538c42e06f9ce9cbd2cd","artifactType":"application/vnd.oci.empty.v1+json"}]}"#
    static let cosignReferrer =
        #"{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.empty.v1+json","size":2,"digest":"sha256:44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a","artifactType":"application/vnd.dev.sigstore.bundle.v0.3+json"},"layers":[{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json","size":647,"digest":"sha256:a3ae3975377d9b1a250ba2cbd1858076a539cb3c7bd989b84aca7f9a83375ee8"}],"annotations":{"dev.sigstore.bundle.content":"dsse-envelope","dev.sigstore.bundle.predicateType":"https://sigstore.dev/cosign/sign/v1","org.opencontainers.image.created":"2026-11-21T18:27:56Z"},"subject":{"mediaType":"application/vnd.oci.image.manifest.v1+json","size":13450,"digest":"sha256:687aa4e5ae5d5397ab3ef052b995686daeff679bac7d98f7a762fce6d68bfb6e"},"artifactType":"application/vnd.dev.sigstore.bundle.v0.3+json"}"#

    static let subject = OCIDigest.of(Data("the signed image's manifest".utf8))

    // A referrer's manifest kept in the fake, and its descriptor without a type, as a tag schema entry starts.
    static func referrer(
        of subject: OCIDigest, in fake: FakeOCIRegistry, artifactType: String? = CosignSignature.bundleMediaType,
        config: String = OCIMediaType.empty, note: String = "1"
    ) throws -> OCIDescriptor {
        let empty = Data("{}".utf8)
        let manifest = try OCIManifest(
            artifactType: artifactType,
            config: OCIDescriptor(mediaType: config, digest: OCIDigest.of(empty), size: 2),
            layers: [], subject: OCIDescriptor(mediaType: OCIMediaType.imageManifest, digest: subject, size: 1),
            annotations: ["note": note]
        ).encoded()
        let digest = OCIDigest.of(manifest)
        fake.putManifest(manifest, mediaType: OCIMediaType.imageManifest, in: "acme/base", as: "\(digest)")
        return OCIDescriptor(mediaType: OCIMediaType.imageManifest, digest: digest, size: UInt64(manifest.count))
    }

    static func listed(_ entry: OCIDescriptor, as artifactType: String?) -> OCIDescriptor {
        var entry = entry
        entry.artifactType = artifactType
        return entry
    }

    static func tag(_ entries: [OCIDescriptor], of subject: OCIDigest, in fake: FakeOCIRegistry) throws {
        fake.serveReferrers(false)
        fake.putManifest(
            try OCIIndex(manifests: entries).encoded(), mediaType: OCIMediaType.imageIndex, in: "acme/base",
            as: "sha256-\(subject.hex)")
    }

    func manifestReads(_ fake: FakeOCIRegistry, of entries: [OCIDescriptor]) -> Int {
        let paths = Set(entries.map { "/v2/acme/base/manifests/\($0.digest)" })
        return fake.requests.filter { $0.method == "GET" && paths.contains($0.path) }.count
    }

    @Test func readsCosignsTagSchemaEntryByTheManifestItNames() async throws {
        let fake = FakeOCIRegistry()
        fake.serveReferrers(false)
        let index = Data(Self.cosignIndex.utf8)
        let referrer = Data(Self.cosignReferrer.utf8)
        #expect(OCIDigest.of(index).hex == "e3e98107570d7c17fcc7b209b7b4624e1caf4f5b0f87e52691ba1178e20e555d")
        #expect(OCIDigest.of(referrer).hex == "957c968cd5cc793d17a63812a322104ec960ab45d6ed538c42e06f9ce9cbd2cd")
        let subject = try #require(
            OCIDigest("sha256:687aa4e5ae5d5397ab3ef052b995686daeff679bac7d98f7a762fce6d68bfb6e"))
        fake.putManifest(index, mediaType: OCIMediaType.imageIndex, in: "acme/base", as: "sha256-\(subject.hex)")
        fake.putManifest(
            referrer, mediaType: OCIMediaType.imageManifest, in: "acme/base", as: "\(OCIDigest.of(referrer))")

        let found = try await repository(fake).referrers(of: subject, artifactType: CosignSignature.bundleMediaType)
        #expect(found.map(\.digest) == [OCIDigest.of(referrer)])
        #expect(found.first?.artifactType == CosignSignature.bundleMediaType)
        #expect(found.first?.size == 879)
        #expect(found.first?.annotations?["dev.sigstore.bundle.predicateType"] == CosignSignature.predicateType)
        #expect(try await repository(fake).referrers(of: subject, artifactType: "application/other").isEmpty)
    }

    @Test func anEntryWithoutATypeTakesItsManifestsElseItsConfigs() async throws {
        let fake = FakeOCIRegistry()
        let typed = try Self.referrer(of: Self.subject, in: fake, note: "typed")
        let byConfig = try Self.referrer(
            of: Self.subject, in: fake, artifactType: nil, config: CosignSignature.bundleMediaType, note: "config")
        let emptyType = try Self.referrer(
            of: Self.subject, in: fake, artifactType: "", config: CosignSignature.bundleMediaType, note: "empty")
        let image = try Self.referrer(
            of: Self.subject, in: fake, artifactType: nil, config: "application/vnd.oci.image.config.v1+json",
            note: "image")
        try Self.tag([typed, byConfig, emptyType, image], of: Self.subject, in: fake)

        let found = try await repository(fake).referrers(
            of: Self.subject, artifactType: CosignSignature.bundleMediaType)
        #expect(found.map(\.digest) == [typed.digest, byConfig.digest, emptyType.digest])
        #expect(found.allSatisfy { $0.artifactType == CosignSignature.bundleMediaType })
    }

    @Test func anEntryOfAnotherSubjectOrWithoutItsManifestIsLeftOut() async throws {
        let fake = FakeOCIRegistry()
        let signature = try Self.referrer(of: Self.subject, in: fake, note: "this image")
        let other = try Self.referrer(of: OCIDigest.of(Data("another image".utf8)), in: fake, note: "another image")
        let gone = OCIDescriptor(
            mediaType: OCIMediaType.imageManifest, digest: OCIDigest.of(Data("deleted".utf8)), size: 7)
        try Self.tag(
            [signature, other, gone].map { Self.listed($0, as: OCIMediaType.empty) }, of: Self.subject, in: fake)

        let found = try await repository(fake).referrers(
            of: Self.subject, artifactType: CosignSignature.bundleMediaType)
        #expect(found.map(\.digest) == [signature.digest])
    }

    // An entry of the type asked for is kept as it is; its subject is checked when the caller reads it.
    @Test func anEntryOfTheTypeAskedForIsKeptWithoutReadingItsManifest() async throws {
        let fake = FakeOCIRegistry()
        let entry = Self.listed(
            OCIDescriptor(mediaType: OCIMediaType.imageManifest, digest: OCIDigest.of(Data("unread".utf8)), size: 6),
            as: CosignSignature.bundleMediaType)
        try Self.tag([entry], of: Self.subject, in: fake)

        let found = try await repository(fake).referrers(
            of: Self.subject, artifactType: CosignSignature.bundleMediaType)
        #expect(found == [entry])
        #expect(manifestReads(fake, of: [entry]) == 0)
    }

    @Test func readsAtMostSoManyManifestsOfAnIndexEachWithinItsLimit() async throws {
        let fake = FakeOCIRegistry()
        let large = Self.listed(
            OCIDescriptor(
                mediaType: OCIMediaType.imageManifest,
                digest: try Self.referrer(of: Self.subject, in: fake, note: "large").digest,
                size: UInt64(OCIRegistryClient.referrerLimit + 1)),
            as: OCIMediaType.empty)
        let entries = try (0..<OCIRegistryClient.mostReferrerReads + 4).map {
            Self.listed(try Self.referrer(of: Self.subject, in: fake, note: "\($0)"), as: OCIMediaType.empty)
        }
        try Self.tag([large] + entries, of: Self.subject, in: fake)

        let found = try await repository(fake).referrers(
            of: Self.subject, artifactType: CosignSignature.bundleMediaType)
        #expect(found.map(\.digest) == entries.prefix(OCIRegistryClient.mostReferrerReads).map(\.digest))
        #expect(manifestReads(fake, of: entries) == OCIRegistryClient.mostReferrerReads)
        #expect(manifestReads(fake, of: [large]) == 0)
    }

    @Test func anEntrysManifestIsCheckedAgainstItsDigest() async throws {
        let fake = FakeOCIRegistry()
        let named = OCIDigest.of(Data("the manifest the entry names".utf8))
        let served = try Self.referrer(of: Self.subject, in: fake, note: "served")
        fake.putManifest(
            try #require(fake.manifest(in: "acme/base", "\(served.digest)")), mediaType: OCIMediaType.imageManifest,
            in: "acme/base", as: "\(named)")
        let entry = Self.listed(
            OCIDescriptor(mediaType: OCIMediaType.imageManifest, digest: named, size: served.size),
            as: OCIMediaType.empty)
        try Self.tag([entry], of: Self.subject, in: fake)

        await #expect(
            throws: ServiceError.imageTransfer(
                .digestMismatch(reference: fake.reference("acme/base").description, digest: "\(named)"))
        ) {
            _ = try await repository(fake).referrers(of: Self.subject, artifactType: CosignSignature.bundleMediaType)
        }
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
