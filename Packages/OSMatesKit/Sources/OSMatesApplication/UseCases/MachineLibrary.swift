import Foundation
import OSMatesDomain

public actor MachineLibrary {
    public let catalog: [GuestImage]
    private let store: any MachineStore
    private let images: any ImageProvider
    private let restoreImages: any RestoreImageCatalog
    private let secrets: any SecretStore
    private let resolvers: any HostResolvers
    private let defaultUser: String
    private let hostBuild: String?
    // Creating a machine can wait minutes for a download or an installation, so its name is reserved meanwhile.
    private var reservedNames: Set<String> = []

    public init(
        store: any MachineStore,
        images: any ImageProvider,
        restoreImages: any RestoreImageCatalog,
        secrets: any SecretStore,
        resolvers: any HostResolvers,
        catalog: [GuestImage] = GuestImage.catalog,
        defaultUser: String,
        hostBuild: String? = nil
    ) {
        self.hostBuild = hostBuild
        self.store = store
        self.images = images
        self.restoreImages = restoreImages
        self.secrets = secrets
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

    // The spec of a boot, with the guest account to provision on the first boot of a macOS machine.
    public func startSpec(for machine: MachineConfiguration) throws -> VirtualMachineSpec {
        var spec = spec(for: machine)
        if machine.operatingSystem == .macOS, !machine.account.isProvisioned, let password = try password(of: machine) {
            spec.provisioning = GuestProvisioning(
                fullName: machine.account.user, user: machine.account.user, password: password,
                enablesRemoteLogin: machine.account.enablesRemoteLogin)
        }
        return spec
    }

    // The display a machine starts with, of its display rule.
    public func setDisplay(_ display: DisplaySpec, of machine: MachineConfiguration) async throws {
        guard var changed = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        changed.display = display
        do {
            try changed.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        try await storing { try await store.update(changed) }
    }

    // macOS creates the account on the machine's first boot only.
    public func markProvisioned(_ id: VirtualMachineID) async {
        guard var machine = try? await machines().first(where: { $0.id == id }), !machine.account.isProvisioned else {
            return
        }
        machine.account.isProvisioned = true
        try? await store.update(machine)
    }

    // The account's password, which the Keychain keeps for signing in (ADR-0034).
    public func password(of machine: MachineConfiguration) throws -> String? {
        try mapStorageErrors { try secrets.secret(for: machine.id.description) }
    }

    public func setPassword(_ password: String, of machine: MachineConfiguration) throws {
        guard machine.operatingSystem != .linux else {
            throw ServiceError.invalidSpecification("Linux machines from the library sign in with SSH keys.")
        }
        guard !password.isEmpty else { throw ServiceError.invalidSpecification("The password is empty.") }
        try mapStorageErrors { try secrets.store(password, for: machine.id.description) }
    }

    public func create(_ request: MachineRequest) async throws -> MachineConfiguration {
        guard let image = catalog.first(where: { $0.id == request.image }) else {
            throw ServiceError.unknownImage(request.image)
        }
        let machine = try newMachine(for: request, operatingSystem: .linux)
        try await reserve(machine.name)
        defer { reservedNames.remove(machine.name) }

        let base: BaseImage
        do {
            base = try await images.baseImage(of: image)
        } catch {
            throw ServiceError.imageUnavailable(String(describing: error))
        }
        var created = machine
        created.source = ImageSource(image: image.id, digest: base.digest.description)
        guard let seed = seed(for: created) else {
            throw ServiceError.invalidSpecification("A machine from an image needs a network.")
        }
        try await storing { _ = try await store.create(created, rootDiskFrom: base.url, seed: seed) }
        return created
    }

    // A macOS machine in a staging bundle, and the spec that installs macOS into it. The name stays reserved until
    // `commitStaged` or `discardStaged`.
    public func stageMacOS(_ request: MachineRequest) async throws -> (MachineConfiguration, VirtualMachineSpec) {
        var machine = try newMachine(for: request, operatingSystem: .macOS)
        if let password = request.password {
            do {
                try GuestProvisioning(fullName: machine.account.user, user: machine.account.user, password: password)
                    .validate()
            } catch {
                throw ServiceError.invalidSpecification(String(describing: error))
            }
        }
        try await reserve(machine.name)
        do {
            let image: RestoreImage
            let file: URL
            do {
                if let file = request.restoreImageFile {
                    image = try await restoreImages.image(at: file)
                } else {
                    image = try await restoreImages.latest()
                }
                guard machine.cpuCount >= image.minimumCPUCount, machine.memorySize >= image.minimumMemorySize else {
                    throw ServiceError.invalidSpecification(
                        "macOS \(image.version) needs at least \(image.minimumCPUCount) CPUs and "
                            + "\(image.minimumMemorySize >> 30) GiB of memory.")
                }
                file = try await images.restoreImage(image)
            } catch let error as ServiceError {
                throw error
            } catch {
                throw ServiceError.imageUnavailable(String(describing: error))
            }
            machine.source = ImageSource(image: RestoreImage.catalogID, build: image.build)
            machine.account.isProvisioned = request.password == nil
            let bundle = try await storing { try await store.stage(machine) }
            if let password = request.password {
                try mapStorageErrors { try secrets.store(password, for: machine.id.description) }
            }
            var install = machine.spec(in: bundle)
            install.boot = .macOS(
                MacOSBoot(
                    hardwareModel: bundle.hardwareModel, auxiliaryStorage: bundle.auxiliaryStorage, restoreImage: file))
            install.network = nil
            return (machine, install)
        } catch {
            reservedNames.remove(machine.name)
            throw error
        }
    }

    // A Windows machine in a staging bundle, and the spec that runs Setup in it from the installation media, with
    // the answer file on a second disc. The name stays reserved until `commitStaged` or `discardStaged`.
    public func stageWindows(_ request: MachineRequest) async throws -> (MachineConfiguration, VirtualMachineSpec) {
        let machine = try newMachine(for: request, operatingSystem: .windows)
        guard let media = request.installationMedia else {
            throw ServiceError.invalidSpecification(
                "A Windows machine needs installation media: the ISO image of Windows 11 for Arm from Microsoft.")
        }
        guard let password = request.password, !password.isEmpty else {
            throw ServiceError.invalidSpecification("A Windows machine needs a password for its account.")
        }
        guard machine.name.count <= WindowsInstallation.maximumNameLength, !machine.name.allSatisfy(\.isNumber) else {
            throw ServiceError.invalidSpecification(
                "A Windows machine's name has at most \(WindowsInstallation.maximumNameLength) characters, "
                    + "and not only digits.")
        }
        guard machine.cpuCount >= WindowsInstallation.minimumCPUCount,
            machine.memorySize >= WindowsInstallation.minimumMemorySize,
            machine.diskSize >= WindowsInstallation.minimumDiskSize
        else {
            throw ServiceError.invalidSpecification(
                "Windows 11 needs at least \(WindowsInstallation.minimumCPUCount) CPUs, "
                    + "\(WindowsInstallation.minimumMemorySize >> 30) GiB of memory and a "
                    + "\(WindowsInstallation.minimumDiskSize >> 30) GiB disk.")
        }
        try await reserve(machine.name)
        do {
            let firmware: UEFIFirmware
            do {
                firmware = try await images.firmware(.edk2SecureBoot)
            } catch {
                throw ServiceError.imageUnavailable(String(describing: error))
            }
            var created = machine
            created.source = ImageSource(image: WindowsInstallation.catalogID)
            let answers = WindowsAnswerFile(
                computerName: machine.name.uppercased(), user: machine.account.user, password: password,
                scale: machine.display?.scale ?? 1)
            let bundle = try await storing {
                try await store.stageWindows(created, firmware: firmware, installationMedia: media, answerFile: answers)
            }
            try mapStorageErrors { try secrets.store(password, for: machine.id.description) }
            var install = created.spec(in: bundle)
            install.disks += [.opticalDisc(bundle.installationMedia), .opticalDisc(bundle.answerFile)]
            // Setup installs what the media holds, and asks for no account of Microsoft's, without a network.
            install.network = nil
            return (created, install)
        } catch {
            reservedNames.remove(machine.name)
            throw error
        }
    }

    public func commitStaged(_ machine: MachineConfiguration) async throws {
        defer { reservedNames.remove(machine.name) }
        try await storing { try await store.commitStaged(machine.id) }
    }

    public func discardStaged(_ machine: MachineConfiguration) async {
        defer { reservedNames.remove(machine.name) }
        await store.discardStaged(machine.id)
        try? secrets.removeSecret(for: machine.id.description)
    }

    public nonisolated func console(of spec: VirtualMachineSpec) -> String {
        store.console(of: spec)
    }

    private func newMachine(for request: MachineRequest, operatingSystem: GuestOperatingSystem) throws
        -> MachineConfiguration
    {
        let user = request.user ?? defaultUser
        let machine = MachineConfiguration(
            name: request.name,
            operatingSystem: operatingSystem,
            cpuCount: request.cpuCount,
            memorySize: request.memorySize,
            diskSize: request.diskSize,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: request.display ?? Self.defaultDisplay[operatingSystem],
            account: GuestAccount(
                user: user, authorizedKeys: request.authorizedKeys, enablesRemoteLogin: request.enablesRemoteLogin),
            clipboard: request.clipboard ?? .standard(for: operatingSystem)
        )
        do {
            try machine.validate()
            try GuestUserName.validate(user)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        return machine
    }

    // The size Apple's sample code gives a macOS guest's display. Windows gets a Retina window of 1440 x 900 points,
    // one guest pixel to a screen pixel, at 200% (ADR-0044).
    static let defaultDisplay: [GuestOperatingSystem: DisplaySpec] = [
        .macOS: DisplaySpec(width: 1920, height: 1200), .windows: DisplaySpec(width: 2880, height: 1800, scale: 2),
    ]

    private func reserve(_ name: String) async throws {
        guard !reservedNames.contains(name), try await !machines().contains(where: { $0.name == name }) else {
            throw ServiceError.machineExists(name)
        }
        reservedNames.insert(name)
    }

    // Writes the seed of a Linux machine again before a boot, with the current guest agent and name servers.
    public func refreshSeed(of machine: MachineConfiguration) async throws {
        guard let seed = seed(for: machine) else { return }
        try await storing { try await store.writeSeed(seed, for: machine.id) }
    }

    private func seed(for machine: MachineConfiguration) -> CloudInitSeed? {
        guard machine.operatingSystem == .linux, let macAddress = machine.network?.macAddress else { return nil }
        // The instance stays the same, so cloud-init does not set the machine up again.
        return CloudInitSeed(
            instanceID: machine.id.description.lowercased(),
            hostname: machine.name,
            user: machine.account.user,
            authorizedKeys: machine.account.authorizedKeys,
            macAddress: macAddress,
            nameservers: resolvers.nameservers()
        )
    }

    public func delete(_ machine: MachineConfiguration) async throws {
        try await storing { try await store.delete(machine.id) }
        try? secrets.removeSecret(for: machine.id.description)
    }

    // Folders no share may hold or be inside: the machines' disks and the images new machines start from (ADR-0043).
    public nonisolated var protectedFolders: [URL] {
        [store.library, images.directory]
    }

    public nonisolated func checkShares(_ shares: [SharedFolder]) throws {
        do {
            try SharedFolder.validate(shares, outside: protectedFolders)
        } catch let error as SharedFolderError {
            throw ServiceError.invalidShare(error.description)
        }
    }

    // A change osmatesd has checked, and the machine's worker has applied if it runs.
    public func record(_ change: MachineSettingChange, for machine: MachineConfiguration) async throws {
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        change.apply(to: &current)
        do {
            try current.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        try await storing { try await store.update(current) }
    }

    // MARK: - Clones (ADR-0033)

    // A clone of `source`, from `files` when they hold a snapshot of it. It keeps the source's system, account,
    // password and shares, and gets a new identity: identifier, name, MAC address and machine identifier.
    public func clone(
        _ source: MachineConfiguration, files: SnapshotFiles?, snapshot: String?, as name: String, isEphemeral: Bool,
        owner: MachineOwner?, clipboard: ClipboardSharing? = nil, shares: [SharedFolder]? = nil
    ) async throws -> MachineConfiguration {
        var clone = source
        clone.clipboard = clipboard ?? source.clipboard
        clone.shares = shares ?? source.shares
        clone.id = VirtualMachineID()
        clone.name = name
        clone.createdAt = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
        clone.isEphemeral = isEphemeral
        clone.owner = owner
        clone.origin = MachineOrigin(machine: source.id, name: source.name, snapshot: snapshot)
        clone.network = source.network.map { network in
            switch network {
            case .nat: .nat(macAddress: MACAddress.randomLocallyAdministered())
            case .vmnet(let spec, let ownership, _):
                .vmnet(network: spec, ownership: ownership, macAddress: MACAddress.randomLocallyAdministered())
            }
        }
        do {
            try clone.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        try await reserve(name)
        defer { reservedNames.remove(name) }
        try await storing { _ = try await store.clone(clone, from: source.id, files: files, seed: seed(for: clone)) }
        if let password = try password(of: source) {
            try mapStorageErrors { try secrets.store(password, for: clone.id.description) }
        }
        return clone
    }

    // A file for a running machine's disks while they are cloned, which `discardStagedSnapshot` removes.
    public nonisolated func stagedClone(of machine: MachineConfiguration, _ id: UUID) -> SnapshotFiles {
        store.bundle(for: machine.id).stagedSnapshot(id)
    }

    public func discardStagedClone(of machine: MachineConfiguration, _ id: UUID) async {
        await store.discardStagedSnapshot(id, of: machine.id)
    }

    public nonisolated func snapshotFiles(_ snapshot: SnapshotRecord, of machine: MachineConfiguration)
        -> SnapshotFiles
    {
        store.bundle(for: machine.id).snapshot(snapshot.id)
    }

    // MARK: - Snapshots (ADR-0013)

    public func snapshots(of machine: MachineConfiguration) async throws -> [SnapshotRecord] {
        try await storing { try await store.snapshots(of: machine.id) }
    }

    public func snapshot(named name: String, of machine: MachineConfiguration) async throws -> SnapshotRecord {
        let snapshots = try await snapshots(of: machine)
        guard
            let snapshot = snapshots.last(where: {
                $0.name == name || $0.id.uuidString.caseInsensitiveCompare(name) == .orderedSame
            })
        else { throw ServiceError.noSuchSnapshot(name) }
        return snapshot
    }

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

    public nonisolated func stagedSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) -> URL {
        store.bundle(for: machine.id).stagedSnapshot(snapshot.id).url
    }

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

    private func mapStorageErrors<Result>(_ operation: () throws -> Result) throws -> Result {
        do {
            return try operation()
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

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
