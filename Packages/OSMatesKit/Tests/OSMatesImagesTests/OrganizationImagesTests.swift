import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// ADR-0197: an organization's images through the real client and the fake registry: the listing of its repositories,
// pulls checked against its signing keys before anything is written, and new machines only from its templates.
@Suite(.timeLimit(.minutes(1))) struct OrganizationImagesTests {
    static let mebibyte: UInt64 = 1 << 20

    let store = FakeMachineStore()
    let files: FakeMachineImageFiles
    let fake = FakeOCIRegistry()
    let registries = OCIRegistries(configuration: FakeOCIRegistry.configuration, backoff: .zero)
    let policy = FakeManagedPolicySource()
    let repositories = FakeImageRepositorySettings()
    let signer = FakeImageSigner()

    init() {
        files = FakeMachineImageFiles(store: store)
    }

    func supervisor(edition: Entitlement = .beta) -> VirtualMachineSupervisor {
        VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            editions: Editions(
                source: FakeEditionSource(edition), build: EditionBuild(version: "1.0.0", channel: nil, released: nil)),
            policy: .over(policy))
    }

    func images(edition: Entitlement = .beta) -> MachineImages {
        MachineImages(
            supervisor: supervisor(edition: edition), files: files, registries: registries,
            repositories: repositories, chunkSize: Self.mebibyte)
    }

    var repository: RegistryReference { RegistryReference(registry: fake.host, repository: "acme/base") }

    // A template pushed as `tag`, its manifest's digest.
    @discardableResult
    func push(_ tag: String, publisher: String? = "Jane Doe", name: String = "base") async throws -> OCIDigest {
        if await !store.configurations.values.contains(where: { $0.name == name }) {
            let machine = MachineImagesTests.machine(name)
            try await store.update(machine)
            await files.setFiles(MachineImagesTests.contents, of: machine.id)
        }
        let pushed = try await images().push(
            ImagePushRequest(template: name, reference: fake.reference("acme/base", tag: tag), publisher: publisher),
            job: JobID()
        ) { _ in }
        return try #require(OCIDigest(pushed.digest))
    }

    func pull(_ reference: RegistryReference, as name: String = "copy") async throws -> ImagePullResult {
        try await images().pull(ImagePullRequest(reference: reference, name: name), job: JobID()) { _ in }
    }

    func requireSignatures() throws {
        var managed = ManagedPolicy()
        managed.imageSigningKeys = [try signer.key()]
        policy.set(managed)
    }

    func copy() async -> MachineConfiguration? {
        await store.configurations.values.first { $0.name == "copy" }
    }

    // MARK: - Pulls and signatures

    @Test func aSignedImagePullsAndKeepsItsSignerAndPublisher() async throws {
        let digest = try await push("1.0")
        try signer.sign(digest, in: "acme/base", of: fake)
        try requireSignatures()

        let pulled = try await pull(repository.pinned(to: digest))
        #expect(pulled.digest == digest.description)
        let copy = try #require(await copy())
        #expect(copy.pulledFrom?.signedBy == (try signer.key().id))
        #expect(copy.pulledFrom?.publisher == "Jane Doe")
    }

    // Nothing is written, and no chunk is read, before the signature holds.
    @Test func anUnsignedImageIsRefusedBeforeAnythingIsWritten() async throws {
        let digest = try await push("1.0")
        try requireSignatures()

        await #expect(
            throws: ServiceError.imageTransfer(.unsigned(reference: repository.pinned(to: digest).description))
        ) {
            _ = try await pull(repository.pinned(to: digest))
        }
        #expect(await copy() == nil)
        let chunkReads = fake.requests.filter { $0.method == "GET" && $0.path.contains("/blobs/") }
        #expect(chunkReads.isEmpty)
        #expect(await files.committed.isEmpty)
    }

    @Test func aSignatureByAnotherKeyOrOfAnotherImageIsRefused() async throws {
        let digest = try await push("1.0")
        try requireSignatures()
        try FakeImageSigner().sign(digest, in: "acme/base", of: fake)
        let other = OCIDigest.of(Data("another manifest".utf8))
        try signer.sign(digest, in: "acme/base", of: fake, bundle: try signer.bundle(of: other))

        do {
            _ = try await pull(repository.pinned(to: digest))
            Issue.record("a pull without a signature by the key went through")
        } catch ServiceError.imageTransfer(.badSignature(_, let reason)) {
            #expect(!reason.isEmpty)
        }
        #expect(await copy() == nil)
    }

    // cosign keeps an index under the referrers tag schema where the registry has no referrers API.
    @Test func aRegistryWithoutReferrersIsReadThroughTheTagSchema() async throws {
        let digest = try await push("1.0")
        fake.serveReferrers(false)
        try requireSignatures()
        try signer.sign(digest, in: "acme/base", of: fake, tagSchema: true)

        _ = try await pull(repository.pinned(to: digest))
        #expect(await copy()?.pulledFrom?.signedBy == (try signer.key().id))
        #expect(fake.requests.contains { $0.path == "/v2/acme/base/manifests/sha256-\(digest.hex)" })
    }

    // cosign 3.0.3 gives its tag schema entry the config's type, not the bundle's.
    @Test func aTagSchemaEntryOfTheConfigsTypeListsAndPullsAsSigned() async throws {
        let digest = try await push("1.0")
        fake.serveReferrers(false)
        try requireSignatures()
        repositories.setRepositories([repository])
        try signer.sign(digest, in: "acme/base", of: fake, tagSchema: true)
        let tag = "sha256-\(digest.hex)"
        var index = try OCIIndex.decode(try #require(fake.manifest(in: "acme/base", tag)))
        for entry in index.manifests.indices {
            index.manifests[entry].artifactType = OCIMediaType.empty
        }
        fake.putManifest(try index.encoded(), mediaType: OCIMediaType.imageIndex, in: "acme/base", as: tag)

        let listing = try await images().organizationImages(credentials: [:])
        #expect(listing.images.map(\.signature) == [.verified(by: try signer.key())])
        _ = try await pull(repository.pinned(to: digest))
        #expect(await copy()?.pulledFrom?.signedBy == (try signer.key().id))
    }

    @Test func aPullOutsideTheOrganizationsRepositoriesAsksNothingOfTheRegistry() async throws {
        var managed = ManagedPolicy()
        managed.imageRepositories = [RegistryReference(registry: fake.host, repository: "acme/other")]
        managed.otherMachineSources = false
        policy.set(managed)

        await #expect(throws: ServiceError.managed(.allowOtherMachineSources, managed)) {
            _ = try await pull(fake.reference("acme/base", tag: "1.0"))
        }
        #expect(fake.requests.isEmpty)
    }

    // MARK: - New machines

    @Test func newMachinesComeOnlyFromTheOrganizationsSignedTemplates() async throws {
        let digest = try await push("1.0")
        try signer.sign(digest, in: "acme/base", of: fake)
        var managed = ManagedPolicy()
        managed.imageRepositories = [repository]
        managed.otherMachineSources = false
        managed.imageSigningKeys = [try signer.key()]
        policy.set(managed)
        _ = try await pull(repository.pinned(to: digest))
        let supervisor = supervisor()

        await #expect(throws: ServiceError.managed(.allowOtherMachineSources, managed)) {
            _ = try await supervisor.cloneMachine(CloneRequest(source: "base", name: "local-copy"))
        }
        _ = try await supervisor.cloneMachine(CloneRequest(source: "copy", name: "dev"))
        #expect(await store.configurations.values.contains { $0.name == "dev" })
        await #expect(throws: ServiceError.managed(.allowOtherMachineSources, managed)) {
            _ = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "dev-2"))
        }
        await #expect(throws: ServiceError.managed(.allowOtherMachineSources, managed)) {
            _ = try await supervisor.createMachine(
                MachineRequest(name: "fresh", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        }
    }

    // MARK: - Listing

    @Test func theListingGivesEachTagsDigestPublisherAndSignature() async throws {
        let first = try await push("1.0")
        try signer.sign(first, in: "acme/base", of: fake)
        let second = try await push("1.1", publisher: nil)
        try requireSignatures()
        repositories.setRepositories([repository])
        _ = try await pull(repository.pinned(to: first))

        let listing = try await images().organizationImages(credentials: [:])
        #expect(listing.problems.isEmpty)
        #expect(
            listing.repositories
                == ImageRepositoryList(
                    repositories: [repository.description], managed: false, signingKeys: [try signer.key().id]))
        #expect(listing.images.map(\.tag) == ["1.1", "1.0"], "the signature's tag is no image")
        let signed = try #require(listing.images.first { $0.tag == "1.0" })
        #expect(signed.digest == first.description && signed.publisher == "Jane Doe")
        #expect(signed.signature == .verified(by: try signer.key()) && signed.template == "copy")
        #expect(signed.operatingSystem == .linux && signed.size == 3 * Self.mebibyte)
        let unsigned = try #require(listing.images.first { $0.tag == "1.1" })
        #expect(unsigned.digest == second.description && unsigned.publisher == nil)
        #expect(unsigned.signature == .unsigned && !unsigned.isPullable && unsigned.template == nil)
    }

    @Test func tagsArePagedAndOtherArtifactsLeftOut() async throws {
        try await push("1.0")
        try await push("2.0")
        fake.putManifest(
            Data(#"{"schemaVersion":2,"manifests":[]}"#.utf8), mediaType: OCIMediaType.imageIndex, in: "acme/base",
            as: "index")
        fake.pageTags(by: 1)
        repositories.setRepositories([repository])

        let listing = try await images().organizationImages(credentials: [:])
        #expect(listing.images.map(\.tag) == ["2.0", "1.0"])
        #expect(fake.requests.filter { $0.path.hasSuffix("/tags/list") }.count == 3)
    }

    @Test func aRepositoryThatCantBeListedIsAProblem() async throws {
        try await push("1.0")
        let missing = RegistryReference(registry: fake.host, repository: "acme/missing")
        let locked = FakeOCIRegistry(access: .basic(user: "me", password: "s3cret"))
        let closed = RegistryReference(registry: locked.host, repository: "acme/base")
        repositories.setRepositories([repository, missing, closed])

        let listing = try await images().organizationImages(credentials: [:])
        #expect(listing.images.map(\.tag) == ["1.0"])
        #expect(listing.problems.map(\.repository) == [missing.description, closed.description])
        #expect(listing.problems.last?.problem.contains(locked.host) == true)
    }

    @Test func listingAndSettingNeedTeamAndTheOrganizationsListWins() async throws {
        let free = Entitlement.free(.builtFromSource)
        await #expect(throws: ServiceError.editionRequired(.sharedImages, free)) {
            _ = try await images(edition: free).organizationImages(credentials: [:])
        }
        await #expect(throws: ServiceError.editionRequired(.sharedImages, free)) {
            _ = try await images(edition: free).setImageRepositories([repository])
        }
        repositories.setRepositories([repository])
        #expect(try await images(edition: free).setImageRepositories([]).repositories.isEmpty)

        var managed = ManagedPolicy()
        managed.imageRepositories = [repository]
        policy.set(managed)
        await #expect(throws: ServiceError.managed(.imageRepositories, managed)) {
            _ = try await images().setImageRepositories([])
        }
        #expect(try await images().imageRepositories().managed)
        await #expect(throws: ServiceError.self) {
            policy.set(.unmanaged)
            _ = try await images().setImageRepositories([repository.pinned(to: OCIDigest.of(Data("x".utf8)))])
        }
    }

    @Test func theClientReadsReferrersAndTheirFallback() async throws {
        let digest = try await push("1.0")
        let registry = registries.repository(repository, credential: nil)
        #expect(try await registry.referrers(of: digest, artifactType: CosignSignature.bundleMediaType).isEmpty)
        let referrer = try signer.sign(digest, in: "acme/base", of: fake, tagSchema: true)
        #expect(
            try await registry.referrers(of: digest, artifactType: CosignSignature.bundleMediaType).map(\.digest)
                == [referrer])
        #expect(try await registry.referrers(of: digest, artifactType: "application/other").isEmpty)
        fake.serveReferrers(false)
        #expect(
            try await registry.referrers(of: digest, artifactType: CosignSignature.bundleMediaType).map(\.digest)
                == [referrer])
        #expect(try await registry.tags(limit: 10) == ["1.0", "sha256-\(digest.hex)"])
    }
}
