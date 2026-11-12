import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// A template pushed to a registry in the test process and pulled back as another template, through the real client and
// the library's fakes (ADR-0186).
@Suite(.timeLimit(.minutes(1))) struct MachineImagesTests {
    static let mebibyte: UInt64 = 1 << 20
    static let diskSize: UInt64 = 8 << 30

    let store = FakeMachineStore()
    let files: FakeMachineImageFiles
    let fake = FakeOCIRegistry()
    let registries = OCIRegistries(configuration: FakeOCIRegistry.configuration, backoff: .zero)

    init() {
        files = FakeMachineImageFiles(store: store)
    }

    func images(edition: Entitlement = .beta) -> MachineImages {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            editions: Editions(
                source: FakeEditionSource(edition), build: EditionBuild(version: "1.0.0", channel: nil, released: nil)))
        return MachineImages(supervisor: supervisor, files: files, registries: registries, chunkSize: Self.mebibyte)
    }

    static func machine(_ name: String = "base", template: Bool = true) -> MachineConfiguration {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: diskSize,
            network: .nat(macAddress: .randomLocallyAdministered()), account: GuestAccount(user: "dat"),
            templateSince: template ? Date(timeIntervalSince1970: 1_790_000_000) : nil)
    }

    // Data in the disk's first and its 5 GiB unit, a unit of zeros between, and a variable store of three units.
    static let contents: [String: FakeMachineImageFiles.File] = [
        "disk.img": FakeMachineImageFiles.File(
            size: diskSize,
            ranges: [
                0: Data(repeating: 0x11, count: 4096), mebibyte: Data(count: Int(mebibyte)),
                5 << 30: Data(repeating: 0x22, count: Int(mebibyte)),
            ]),
        "nvram.bin": FakeMachineImageFiles.File(size: 3 * mebibyte, ranges: [mebibyte + 7: Data([1, 2, 3])]),
    ]

    func template(_ name: String = "base") async throws -> MachineConfiguration {
        let machine = Self.machine(name)
        try await store.update(machine)
        await files.setFiles(Self.contents, of: machine.id)
        return machine
    }

    func reference(_ tag: String = "1.0") -> RegistryReference {
        fake.reference("acme/base", tag: tag)
    }

    func push(_ images: MachineImages, _ name: String = "base") async throws -> ImagePushResult {
        try await images.push(ImagePushRequest(template: name, reference: reference()), job: JobID()) { _ in }
    }

    func pull(_ images: MachineImages, as name: String = "copy", reference: RegistryReference? = nil) async throws
        -> ImagePullResult
    {
        try await images.pull(ImagePullRequest(reference: reference ?? self.reference(), name: name), job: JobID()) {
            _ in
        }
    }

    @Test func aTemplateGoesUpAndComesBackAsATemplate() async throws {
        _ = try await template()
        let images = images()

        let pushed = try await push(images)
        #expect(pushed.chunks == 3, "the units with data alone")
        #expect(pushed.uploadedChunks == 3 && pushed.size == 3 * Self.mebibyte)
        #expect(pushed.reference == reference().description)
        #expect(fake.manifest(in: "acme/base", "1.0").map(OCIDigest.of)?.description == pushed.digest)

        let pulled = try await pull(images)
        #expect(pulled.digest == pushed.digest && pulled.downloadedChunks == 3 && pulled.chunks == 3)
        let copy = try #require(await store.configurations.values.first { $0.name == "copy" })
        #expect(copy.isTemplate && copy.pulledFrom?.digest == pushed.digest)
        #expect(copy.id != Self.machine().id)
        let received = try #require(await files.committed[copy.id])
        for (path, file) in Self.contents {
            let got = try #require(received[path])
            #expect(got.size == file.size)
            for offset in [0, Self.mebibyte, 5 << 30] where offset < file.size {
                #expect(
                    got.bytes(at: offset, length: Self.mebibyte) == file.bytes(at: offset, length: Self.mebibyte),
                    "\(path) at \(offset)")
            }
        }
    }

    @Test func aSecondPushSendsNothingNewAndGivesTheSameDigest() async throws {
        _ = try await template()
        let images = images()
        let first = try await push(images)
        let uploads = fake.completedUploads
        let second = try await push(images)
        #expect(second.uploadedChunks == 0 && second.uploadedBytes == 0)
        #expect(second.digest == first.digest)
        #expect(fake.completedUploads == uploads)
    }

    @Test func pushingNeedsProAndPullingDoesNot() async throws {
        _ = try await template()
        let free = Entitlement.free(.builtFromSource)
        await #expect(throws: ServiceError.editionRequired(.templatePush, free)) {
            _ = try await push(images(edition: free))
        }
        #expect(fake.requests.isEmpty)
        _ = try await push(images())
        _ = try await pull(images(edition: free))
        #expect(await store.configurations.values.contains { $0.name == "copy" })
    }

    @Test func onlyATemplateIsPushed() async throws {
        try await store.update(Self.machine("dev", template: false))
        await #expect(throws: ServiceError.notATemplate("dev")) { _ = try await push(images(), "dev") }
    }

    @Test func aPullThatStoppedGoesOnFromWhatItWrote() async throws {
        _ = try await template()
        let images = images()
        _ = try await push(images)
        await files.fillVolume(after: 1)
        await #expect(throws: ServiceError.self) { _ = try await pull(images) }
        #expect(await !store.configurations.values.contains { $0.name == "copy" }, "nothing joins before it's whole")

        await files.fillVolume(after: nil)
        let blobReads = fake.requests.filter { $0.method == "GET" && $0.path.contains("/blobs/") }.count
        let pulled = try await pull(images)
        #expect(pulled.downloadedChunks == 2 && pulled.chunks == 3)
        #expect(fake.requests.filter { $0.method == "GET" && $0.path.contains("/blobs/") }.count == blobReads + 3)
    }

    @Test func aChunkDamagedSinceItWasWrittenComesAgain() async throws {
        _ = try await template()
        let images = images()
        let pushed = try await push(images)
        await files.fillVolume(after: 1)
        await #expect(throws: ServiceError.self) { _ = try await pull(images) }
        let digest = try #require(OCIDigest(pushed.digest))
        let stored = try #require(fake.manifest(in: "acme/base", "1.0"))
        let manifest = try OCIManifest.decode(stored)
        let config = try #require(fake.blob(manifest.config.digest, in: "acme/base"))
        let layout = try MachineImageLayout(manifest: manifest, config: config, reference: reference().description)
        await files.damage(layout.chunks[0], in: digest)

        await files.fillVolume(after: nil)
        #expect(try await pull(images).downloadedChunks == 3)
    }

    @Test func bytesThatAreNotTheirDigestNeverJoinTheLibrary() async throws {
        _ = try await template()
        let images = images()
        _ = try await push(images)
        let chunk = try #require(fake.blobs(in: "acme/base").first { $0.value.count == Int(Self.mebibyte) }?.key)
        fake.corrupt(chunk)
        await #expect(
            throws: ServiceError.imageTransfer(
                .digestMismatch(reference: reference().description, digest: chunk.description))
        ) {
            _ = try await pull(images)
        }
        #expect(await !store.configurations.values.contains { $0.name == "copy" })
    }

    @Test func aDigestPinsThePull() async throws {
        _ = try await template()
        let images = images()
        let pushed = try await push(images)
        let digest = try #require(OCIDigest(pushed.digest))
        let pinned = RegistryReference(registry: fake.host, repository: "acme/base", digest: digest)
        #expect(try await pull(images, reference: pinned).digest == pushed.digest)

        // A registry that answers a digest with another manifest.
        let other = try #require(fake.manifest(in: "acme/base", "1.0")) + Data(" ".utf8)
        let lied = OCIDigest.of(Data("another".utf8))
        fake.putManifest(other, mediaType: OCIMediaType.imageManifest, in: "acme/base", as: lied.description)
        await #expect(
            throws: ServiceError.imageTransfer(
                .digestMismatch(
                    reference: RegistryReference(registry: fake.host, repository: "acme/base", digest: lied)
                        .description,
                    digest: lied.description))
        ) {
            _ = try await pull(
                images, as: "other",
                reference: RegistryReference(registry: fake.host, repository: "acme/base", digest: lied))
        }
    }

    @Test func anIndexOrAContainerImageIsNotAMachine() async throws {
        let images = images()
        fake.putManifest(
            Data(#"{"schemaVersion":2,"manifests":[]}"#.utf8), mediaType: OCIMediaType.imageIndex, in: "acme/base",
            as: "index")
        await #expect(throws: ServiceError.self) { _ = try await pull(images, reference: reference("index")) }
        let config = Data("{}".utf8)
        fake.putBlob(config, in: "acme/base")
        let container = try OCIManifest(
            artifactType: nil,
            config: OCIDescriptor(
                mediaType: "application/vnd.oci.image.config.v1+json", digest: OCIDigest.of(config),
                size: UInt64(config.count)),
            layers: []
        ).encoded()
        fake.putManifest(container, mediaType: OCIMediaType.imageManifest, in: "acme/base", as: "container")
        do {
            _ = try await pull(images, reference: reference("container"))
            Issue.record("a container image was pulled")
        } catch ServiceError.imageTransfer(.notAMachineImage(_, let reason)) {
            #expect(reason == "it is not an OSMates machine")
        }
    }

    @Test func theNameMustBeFree() async throws {
        _ = try await template()
        let images = images()
        _ = try await push(images)
        await #expect(throws: ServiceError.machineExists("base")) { _ = try await pull(images, as: "base") }
    }
}
