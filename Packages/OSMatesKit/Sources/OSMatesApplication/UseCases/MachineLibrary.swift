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
    /// Names of machines being created. Creating one can wait minutes for a download, and other requests are
    /// served meanwhile, so the name is reserved until the bundle exists.
    private var reservedNames: Set<String> = []

    public init(
        store: any MachineStore,
        images: any ImageProvider,
        resolvers: any HostResolvers,
        catalog: [GuestImage] = GuestImage.catalog,
        defaultUser: String
    ) {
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
}
