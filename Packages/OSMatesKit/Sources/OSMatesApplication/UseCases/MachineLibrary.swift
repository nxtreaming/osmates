import Foundation
import OSMatesDomain

/// The machines that persist between runs, in bundles (ADR-0014), and how they are made from vendor images
/// (ADR-0015). Runs inside `osmatesd`, which is the only process that changes the library.
public actor MachineLibrary {
    public let catalog: [GuestImage]
    private let store: any MachineStore
    private let images: any ImageProvider
    private let resolvers: any HostResolvers
    private let defaultUser: String
    /// The host's macOS build, recorded with memory snapshots.
    private let hostBuild: String?
    /// Names of machines being created. Creating one can wait minutes for a download, and other requests are
    /// served meanwhile, so the name is reserved until the bundle exists.
    private var reservedNames: Set<String> = []

    public init(
        store: any MachineStore,
        images: any ImageProvider,
        resolvers: any HostResolvers,
        catalog: [GuestImage] = GuestImage.catalog,
        defaultUser: String,
        hostBuild: String? = nil
    ) {
        self.hostBuild = hostBuild
        self.store = store
        self.images = images
        self.resolvers = resolvers
        self.catalog = catalog
        self.defaultUser = defaultUser
    }

    public func machines() async throws -> [MachineConfiguration] {
        do {
            return try await store.machines()
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

    /// The machine whose name, or identifier, is `name`.
    public func machine(named name: String) async throws -> MachineConfiguration {
        let machines = try await machines()
        guard
            let machine = machines.first(where: {
                $0.name == name || $0.id.description.caseInsensitiveCompare(name) == .orderedSame
            })
        else { throw ServiceError.noSuchMachine(name) }
        return machine
    }

    public nonisolated func spec(for machine: MachineConfiguration) -> VirtualMachineSpec {
        machine.spec(in: store.bundle(for: machine.id))
    }

    public func create(_ request: MachineRequest) async throws -> MachineConfiguration {
        guard let image = catalog.first(where: { $0.id == request.image }) else {
            throw ServiceError.unknownImage(request.image)
        }
        let user = request.user ?? defaultUser
        let macAddress = MACAddress.randomLocallyAdministered()
        var machine = MachineConfiguration(
            name: request.name,
            cpuCount: request.cpuCount,
            memorySize: request.memorySize,
            diskSize: request.diskSize,
            network: .nat(macAddress: macAddress),
            display: request.display
        )
        do {
            try machine.validate()
            try GuestUserName.validate(user)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        guard !reservedNames.contains(machine.name), try await !machines().contains(where: { $0.name == machine.name })
        else { throw ServiceError.machineExists(machine.name) }
        reservedNames.insert(machine.name)
        defer { reservedNames.remove(machine.name) }

        let base: BaseImage
        do {
            base = try await images.baseImage(of: image)
        } catch {
            throw ServiceError.imageUnavailable(String(describing: error))
        }
        machine.source = ImageSource(image: image.id, digest: base.digest.description)
        let seed = CloudInitSeed(
            instanceID: machine.id.description.lowercased(),
            hostname: machine.name,
            user: user,
            authorizedKeys: request.authorizedKeys,
            macAddress: macAddress,
            nameservers: resolvers.nameservers()
        )
        do {
            _ = try await store.create(machine, rootDiskFrom: base.url, seed: seed)
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
        return machine
    }

    public func delete(_ machine: MachineConfiguration) async throws {
        do {
            try await store.delete(machine.id)
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

    // MARK: - Snapshots (ADR-0013)

    public func snapshots(of machine: MachineConfiguration) async throws -> [SnapshotRecord] {
        try await storing { try await store.snapshots(of: machine.id) }
    }

    /// The machine's snapshot with this name or identifier; the newest when several share a name.
    public func snapshot(named name: String, of machine: MachineConfiguration) async throws -> SnapshotRecord {
        let snapshots = try await snapshots(of: machine)
        guard
            let snapshot = snapshots.last(where: {
                $0.name == name || $0.id.uuidString.caseInsensitiveCompare(name) == .orderedSame
            })
        else { throw ServiceError.noSuchSnapshot(name) }
        return snapshot
    }

    /// A record for a new snapshot, named after the time when no name is given.
    public func newSnapshot(named name: String?, includingMemory: Bool) throws -> SnapshotRecord {
        let now = Date.now
        let record = SnapshotRecord(
            name: name ?? now.formatted(.iso8601), createdAt: now, includesMemory: includingMemory,
            hostBuild: includingMemory ? hostBuild : nil)
        do {
            try record.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        return record
    }

    /// Where a running machine's worker writes a new snapshot.
    public nonisolated func stagedSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) -> URL {
        store.bundle(for: machine.id).stagedSnapshot(snapshot.id).url
    }

    /// The memory a snapshot saved.
    public nonisolated func savedState(of snapshot: SnapshotRecord, of machine: MachineConfiguration) -> URL {
        store.bundle(for: machine.id).snapshot(snapshot.id).savedState
    }

    public func stageSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async throws {
        try await storing { try await store.stageSnapshot(snapshot.id, of: machine.id) }
    }

    public func commitSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async throws {
        try await storing { try await store.commitSnapshot(snapshot, of: machine.id) }
    }

    public func discardStagedSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async {
        await store.discardStagedSnapshot(snapshot.id, of: machine.id)
    }

    public func deleteSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async throws {
        try await storing { try await store.deleteSnapshot(snapshot.id, of: machine.id) }
    }

    public func revert(_ machine: MachineConfiguration, to snapshot: SnapshotRecord) async throws {
        try await storing { try await store.revert(machine.id, to: snapshot.id) }
    }

    /// Runs a store operation and reports its failure as a `ServiceError`, which crosses processes.
    private func storing<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        do {
            return try await operation()
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }
}
