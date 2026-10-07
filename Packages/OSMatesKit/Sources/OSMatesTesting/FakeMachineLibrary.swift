import Foundation
import OSMatesApplication
import OSMatesDomain

/// A `MachineStore` that keeps bundles in memory and records what each was created from.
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

    public func delete(_ id: VirtualMachineID) async throws {
        if let failure { throw failure }
        configurations[id] = nil
    }

    public nonisolated func bundle(for id: VirtualMachineID) -> MachineBundle {
        MachineBundle(library: URL(filePath: "/fake/Machines", directoryHint: .isDirectory), id: id)
    }

    public private(set) var snapshotRecords: [VirtualMachineID: [SnapshotRecord]] = [:]
    public private(set) var staged: [VirtualMachineID: Set<UUID>] = [:]
    public private(set) var reverts: [(machine: VirtualMachineID, snapshot: UUID)] = []

    public func snapshots(of id: VirtualMachineID) async throws -> [SnapshotRecord] {
        snapshotRecords[id] ?? []
    }

    public func stageSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws {
        if let failure { throw failure }
        staged[id, default: []].insert(snapshot)
    }

    public func commitSnapshot(_ record: SnapshotRecord, of id: VirtualMachineID) async throws {
        if let failure { throw failure }
        staged[id]?.remove(record.id)
        snapshotRecords[id, default: []].append(record)
    }

    public func discardStagedSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async {
        staged[id]?.remove(snapshot)
    }

    public func deleteSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws {
        snapshotRecords[id]?.removeAll { $0.id == snapshot }
    }

    public func revert(_ id: VirtualMachineID, to snapshot: UUID) async throws {
        reverts.append((id, snapshot))
    }
}

/// An `ImageProvider` that answers at once, or after `release()` when it is told to wait.
public actor FakeImageProvider: ImageProvider {
    public private(set) var requests: [String] = []
    public var failure: (any Error)?
    private var waiting = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func setFailure(_ error: (any Error)?) {
        failure = error
    }

    /// Makes later requests wait until `release()`, like a long download.
    public func holdRequests() {
        waiting = true
    }

    public func release() {
        waiting = false
        for waiter in waiters { waiter.resume() }
        waiters = []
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

extension MachineLibrary {
    /// A library on fakes.
    public static func fake(
        store: FakeMachineStore = FakeMachineStore(),
        images: FakeImageProvider = FakeImageProvider(),
        resolvers: FakeHostResolvers = FakeHostResolvers(),
        defaultUser: String = "dat"
    ) -> MachineLibrary {
        MachineLibrary(store: store, images: images, resolvers: resolvers, defaultUser: defaultUser)
    }
}
