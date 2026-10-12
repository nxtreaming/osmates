import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public actor FakeMachineStore: MachineStore {
    public private(set) var configurations: [VirtualMachineID: MachineConfiguration] = [:]
    public private(set) var seeds: [VirtualMachineID: CloudInitSeed] = [:]
    public private(set) var baseImages: [VirtualMachineID: URL] = [:]
    public var failure: (any Error)?

    public init() {}

    public func setFailure(_ error: (any Error)?) {
        failure = error
    }

    public func machines() async throws -> [MachineConfiguration] {
        configurations.values.sorted { $0.name < $1.name }
    }

    public func create(_ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: CloudInitSeed)
        async throws -> MachineBundle
    {
        if let failure { throw failure }
        configurations[configuration.id] = configuration
        seeds[configuration.id] = seed
        baseImages[configuration.id] = baseImage
        return bundle(for: configuration.id)
    }

    public private(set) var rewrittenSeeds: [VirtualMachineID: [CloudInitSeed]] = [:]

    public func writeSeed(_ seed: CloudInitSeed, for id: VirtualMachineID) async throws {
        if let failure { throw failure }
        rewrittenSeeds[id, default: []].append(seed)
    }

    public func delete(_ id: VirtualMachineID) async throws {
        if let failure { throw failure }
        configurations[id] = nil
    }

    public func update(_ configuration: MachineConfiguration) async throws {
        if let failure { throw failure }
        configurations[configuration.id] = configuration
    }

    public private(set) var clones: [(clone: VirtualMachineID, source: VirtualMachineID, files: SnapshotFiles?)] = []

    public func clone(
        _ configuration: MachineConfiguration, from source: VirtualMachineID, files: SnapshotFiles?,
        seed: CloudInitSeed?
    ) async throws -> MachineBundle {
        if let failure { throw failure }
        configurations[configuration.id] = configuration
        seeds[configuration.id] = seed
        clones.append((configuration.id, source, files))
        return bundle(for: configuration.id)
    }

    public nonisolated var library: URL { URL(filePath: "/fake/Machines", directoryHint: .isDirectory) }

    public nonisolated func bundle(for id: VirtualMachineID) -> MachineBundle {
        MachineBundle(library: library, id: id)
    }

    public private(set) var staged: [VirtualMachineID: MachineConfiguration] = [:]

    public func stage(_ configuration: MachineConfiguration) async throws -> MachineBundle {
        if let failure { throw failure }
        staged[configuration.id] = configuration
        return MachineBundle(
            url: URL(filePath: "/fake/Machines/.\(configuration.id).creating", directoryHint: .isDirectory))
    }

    public private(set) var answerFiles: [VirtualMachineID: WindowsAnswerFile] = [:]
    public private(set) var installationMedia: [VirtualMachineID: URL] = [:]

    public func stageWindows(
        _ configuration: MachineConfiguration, firmware: UEFIFirmware, installationMedia: URL,
        answerFile: WindowsAnswerFile
    ) async throws -> MachineBundle {
        answerFiles[configuration.id] = answerFile
        self.installationMedia[configuration.id] = installationMedia
        return try await stage(configuration)
    }

    public func commitStaged(_ id: VirtualMachineID) async throws {
        configurations[id] = staged.removeValue(forKey: id)
    }

    private let consoles = Mutex<[VirtualMachineID: String]>([:])

    public nonisolated func setConsole(_ text: String, of id: VirtualMachineID) {
        consoles.withLock { $0[id] = text }
    }

    public nonisolated func console(of spec: VirtualMachineSpec) -> String {
        consoles.withLock { $0[spec.id] ?? "" }
    }

    public func discardStaged(_ id: VirtualMachineID) async {
        staged[id] = nil
    }

    public private(set) var snapshotRecords: [VirtualMachineID: [SnapshotRecord]] = [:]
    public private(set) var stagedSnapshots: [VirtualMachineID: Set<UUID>] = [:]
    public private(set) var reverts: [(machine: VirtualMachineID, snapshot: UUID)] = []

    public func snapshots(of id: VirtualMachineID) async throws -> [SnapshotRecord] {
        snapshotRecords[id] ?? []
    }

    public func stageSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws {
        if let failure { throw failure }
        stagedSnapshots[id, default: []].insert(snapshot)
    }

    public func commitSnapshot(_ record: SnapshotRecord, of id: VirtualMachineID) async throws {
        if let failure { throw failure }
        stagedSnapshots[id]?.remove(record.id)
        snapshotRecords[id, default: []].append(record)
    }

    public func discardStagedSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async {
        stagedSnapshots[id]?.remove(snapshot)
    }

    public func deleteSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws {
        snapshotRecords[id]?.removeAll { $0.id == snapshot }
    }

    public func revert(_ id: VirtualMachineID, to snapshot: UUID) async throws {
        reverts.append((id, snapshot))
    }
}

public actor FakeImageProvider: ImageProvider {
    public nonisolated let directory = URL(filePath: "/fake/Images", directoryHint: .isDirectory)
    public private(set) var requests: [String] = []
    public var failure: (any Error)?
    private var waiting = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func setFailure(_ error: (any Error)?) {
        failure = error
    }

    public func holdRequests() {
        waiting = true
    }

    public func release() {
        waiting = false
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    public func restoreImage(_ image: RestoreImage) async throws -> URL {
        requests.append(RestoreImage.catalogID)
        if let failure { throw failure }
        return image.url.isFileURL ? image.url : URL(filePath: "/fake/Images/macos-\(image.build)/restore.ipsw")
    }

    public func firmware(_ package: FirmwarePackage) async throws -> UEFIFirmware {
        requests.append(package.id)
        if let failure { throw failure }
        let entry = URL(filePath: "/fake/Images/\(package.id)-1", directoryHint: .isDirectory)
        return UEFIFirmware(
            code: entry.appending(path: "code.fd"), variables: entry.appending(path: "variables.fd"), version: "1")
    }

    public func baseImage(of image: GuestImage) async throws -> BaseImage {
        requests.append(image.id)
        if waiting {
            await withCheckedContinuation { waiters.append($0) }
        }
        if let failure { throw failure }
        return BaseImage(
            url: URL(filePath: "/fake/Images/\(image.id).img"),
            digest: FileDigest(algorithm: image.digestAlgorithm, hex: "ab"))
    }
}

public struct FakeHostResolvers: HostResolvers {
    public var servers: [IPv4Address]

    public init(_ servers: [IPv4Address] = []) {
        self.servers = servers
    }

    public func nameservers() -> [IPv4Address] {
        servers
    }
}

public struct FakeRestoreImageCatalog: RestoreImageCatalog {
    public static let latest = RestoreImage(
        url: URL(string: "https://updates.cdn-apple.com/fake/Restore.ipsw") ?? URL(filePath: "/"),
        build: "26A434", version: "27.0.1", minimumCPUCount: 2, minimumMemorySize: 4 << 30)

    public init() {}

    public func latest() async throws -> RestoreImage {
        Self.latest
    }

    public func image(at file: URL) async throws -> RestoreImage {
        var image = Self.latest
        image.url = file
        return image
    }
}

public final class FakeSecretStore: SecretStore {
    private let secrets = Mutex<[String: String]>([:])

    public init() {}

    public var keys: Set<String> {
        secrets.withLock { Set($0.keys) }
    }

    public func store(_ secret: String, for key: String) throws {
        secrets.withLock { $0[key] = secret }
    }

    public func secret(for key: String) throws -> String? {
        secrets.withLock { $0[key] }
    }

    public func removeSecret(for key: String) throws {
        _ = secrets.withLock { $0.removeValue(forKey: key) }
    }
}

extension MachineLibrary {
    public static func fake(
        store: FakeMachineStore = FakeMachineStore(),
        images: FakeImageProvider = FakeImageProvider(),
        secrets: FakeSecretStore = FakeSecretStore(),
        resolvers: FakeHostResolvers = FakeHostResolvers(),
        defaultUser: String = "dat"
    ) -> MachineLibrary {
        MachineLibrary(
            store: store, images: images, restoreImages: FakeRestoreImageCatalog(), secrets: secrets,
            resolvers: resolvers, defaultUser: defaultUser)
    }
}
