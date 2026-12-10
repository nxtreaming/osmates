import Foundation
import OSMatesDomain

public actor MachineLibrary {
    public let catalog: [GuestImage]
    public nonisolated let templates: [MachineTemplate]
    public nonisolated let host: HostCapacity
    let store: any MachineStore
    let images: any ImageProvider
    let restoreImages: any RestoreImageCatalog
    let secrets: any SecretStore
    private let hostNetwork: any HostNetwork
    let bundleLock: any BundleLock
    // Whether machine bundles go into backups, osmatesd's setting (ADR-0124).
    private let settings: any LibrarySettings
    // What a Windows machine's region, keyboards and time zone start from (ADR-0115).
    let hostLocale: any HostLocaleSource
    // Reads another app's machine in a process of its own (ADR-0117), and writes a disk into a file of the person's
    // (ADR-0147).
    let importer: any MachineImporter
    private let exporter: any DiskExporter
    let hostXcode: any HostXcode
    // A switch waits for the switch before it and for staging bundles under way, and a staging bundle for a switch.
    private var backupSwitch: Task<Void, Never>?
    private var bundlesStaging: [UUID: Task<Void, Never>] = [:]
    let defaultUser: String
    // The Mac user's ID, which new Linux machines' accounts get, so that they own the Mac user's files in a share
    // (ADR-0082).
    let hostUserID: UInt32?
    // The Mac's macOS build, which a suspension that does not load names (ADR-0104) and a macOS machine records at its
    // installation (ADR-0132).
    nonisolated let hostBuild: String?
    // The build of OSMates that runs osmatesd, which each library machine records (ADR-0094).
    let appBuild: AppBuild?
    // The CLI ssh runs as its ProxyCommand, the person's ssh configuration, and the names the Mac answers to.
    private let sshCommand: URL
    private let personSSH: any PersonSSHConfiguration
    private let reservedHostNames: Set<String>
    private var sshWrites = 0
    private var sshWriting: Task<Void, any Error>?
    private var servedSSH: (write: Int, names: [VirtualMachineID: SSHNames]) = (0, [:])
    // Names from their check until a creation's record holds them, or while a clone, a pull or a rename is made
    // (ADR-0235 point 4).
    var reservedNames: [MachineNames] = []
    // An imported system UUID from its check until its creation's record holds it, with that import's name: two
    // imports of one machine started together would share a staging bundle (ADR-0117).
    var reservedIdentifiers: [VirtualMachineID: String] = [:]
    private var latest: (image: RestoreImage, at: ContinuousClock.Instant)?
    var downloadSizes: [URL: UInt64] = [:]
    // The digest each disk image download of a creation fetches, whose partial file a delete removes (ADR-0090).
    var downloads: [VirtualMachineID: FileDigest] = [:]
    // The snapshots reverts go to, which retention and deletion leave alone until the revert ends (ADR-0079).
    var revertTargets: Set<UUID> = []
    // An outdated osmatesd takes no file from its replaced bundle (ADR-0093 point 5).
    let gate: UpdateGate
    // OSMates' own folders, the audit trail's among them (ADR-0098 point 12).
    private let protecting: [URL]
    // HostRoom.toRun, which Debug defaults can override to simulate a shortfall (ADR-0104).
    let roomToRun: @Sendable () -> UInt64
    // osmatesd's log, which keeps each refused hardware model (ADR-0132).
    private let log: @Sendable (String) -> Void
    // Where each machine's egress log goes, by its identifier, which outlives the machine (ADR-0086).
    public nonisolated let egressFolder: URL?
    // Where a spec file's machine's disc clones go, by its identifier, in OSMates' caches (ADR-0152).
    private let specFileDiscClones: URL
    // The folder the person chose for the image cache, and its moves; nil keeps it where `images` has it (ADR-0068).
    private let imageCache: ImageCacheLocation?

    public init(
        store: any MachineStore,
        images: any ImageProvider,
        restoreImages: any RestoreImageCatalog,
        secrets: any SecretStore,
        hostNetwork: any HostNetwork,
        bundleLock: any BundleLock,
        settings: any LibrarySettings,
        hostLocale: any HostLocaleSource,
        importer: any MachineImporter,
        exporter: any DiskExporter,
        hostXcode: any HostXcode,
        catalog: [GuestImage] = GuestImage.catalog,
        host: HostCapacity,
        defaultUser: String,
        sshCommand: URL,
        personSSH: any PersonSSHConfiguration,
        macName: String,
        hostBuild: String? = nil,
        appBuild: AppBuild? = nil,
        hostUserID: UInt32? = nil,
        gate: UpdateGate = UpdateGate(),
        protecting: [URL] = [],
        roomToRun: @escaping @Sendable () -> UInt64 = { HostRoom.toRun },
        log: @escaping @Sendable (String) -> Void = { _ in },
        egressFolder: URL? = nil,
        discClones: URL,
        imageCache: ImageCacheLocation? = nil
    ) {
        self.imageCache = imageCache
        self.egressFolder = egressFolder
        specFileDiscClones = discClones
        self.roomToRun = roomToRun
        self.log = log
        self.gate = gate
        self.protecting = protecting
        self.hostBuild = hostBuild
        self.appBuild = appBuild
        self.hostUserID = hostUserID
        self.sshCommand = sshCommand
        self.personSSH = personSSH
        reservedHostNames = SSHHostNames.reserved(macName: macName)
        self.store = store
        self.images = images
        self.restoreImages = restoreImages
        self.secrets = secrets
        self.hostNetwork = hostNetwork
        self.bundleLock = bundleLock
        self.settings = settings
        self.hostLocale = hostLocale
        self.importer = importer
        self.exporter = exporter
        self.hostXcode = hostXcode
        self.catalog = catalog
        templates = MachineTemplate.catalog(images: catalog)
        self.host = host
        self.defaultUser = defaultUser
    }

    public func machines() async throws -> [MachineConfiguration] {
        do {
            return try await store.machines()
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

    // An agent's request and a lease's start read the one machine they name (ADR-0074 point 14).
    public func machine(id: VirtualMachineID) async -> MachineConfiguration? {
        try? await store.machine(id)
    }

    // By identifier, host name or name (ADR-0235 point 7). A machine whose volume is not attached is named in the
    // refusal, so that nothing of it is made again elsewhere (ADR-0159).
    public func machine(named name: String) async throws -> MachineConfiguration {
        let reference = MachineReference(name)
        guard let machine = reference.resolve(try await machines()) else {
            if let offline = reference.resolve(await store.offlineMachines().map(\.configuration)) {
                let volume = await store.offlineMachines().first { $0.configuration.id == offline.id }?.volume ?? ""
                throw ServiceError.machineOffline(machine: offline.name, volume: volume)
            }
            throw ServiceError.noSuchMachine(name)
        }
        return machine
    }

    // MARK: - Names (ADR-0235)

    // Every name in use: the library's machines, online and offline, its creations, and the names a check, a clone, a
    // pull or a rename holds.
    public func nameIndex() async throws -> MachineNameIndex {
        var entries = try await machines().map {
            MachineNameIndex.Entry(.machine($0.id), name: $0.name, hostName: $0.hostName)
        }
        entries += await store.offlineMachines().map {
            MachineNameIndex.Entry(
                .machine($0.configuration.id), name: $0.configuration.name, hostName: $0.configuration.hostName)
        }
        entries += try await creations().map {
            MachineNameIndex.Entry(.creation($0.id), name: $0.name, hostName: $0.hostName)
        }
        return MachineNameIndex(entries + reservedNames.map { MachineNameIndex.Entry(.reserved, $0) })
    }

    // A name normalized and checked, with a host name: the one given, checked, else one made from the name and numbered
    // past the names in use.
    func names(
        _ name: String, hostName: String?, system: GuestOperatingSystem, windowsFromISO: Bool = false,
        besides id: VirtualMachineID? = nil
    ) async throws -> MachineNames {
        let name = MachineName.normalized(name)
        if let problem = MachineName.problem(of: name) {
            throw ServiceError.invalidMachineName(MachineRequestProblem(.name, .name(problem)))
        }
        if let hostName {
            try Self.checkHostName(hostName, windowsFromISO: windowsFromISO)
            return MachineNames(name: name, hostName: hostName)
        }
        let index = try await nameIndex()
        return MachineNames(
            name: name,
            hostName: HostName.derived(from: name, system: system, windowsFromISO: windowsFromISO) {
                index.isTaken($0, besides: id)
            })
    }

    static func checkHostName(_ hostName: String, windowsFromISO: Bool) throws {
        guard HostName.isValid(hostName) else {
            throw ServiceError.invalidMachineName(MachineRequestProblem(.hostName, .hostNameNotALabel))
        }
        if windowsFromISO, let reason = HostName.windowsProblem(of: hostName) {
            throw ServiceError.invalidMachineName(MachineRequestProblem(.hostName, reason))
        }
    }

    // MARK: - Volumes (ADR-0159)

    public func offlineMachines() async -> [OfflineMachine] {
        await store.offlineMachines()
    }

    public func volumes() async -> [MachineVolume] {
        await store.volumes()
    }

    public func volume(of machine: MachineConfiguration) async -> MachineVolume? {
        await store.volume(of: machine.id)
    }

    // The volume a request or a move names, by its UUID or its name, checked: an APFS volume attached to this Mac.
    public func volume(named name: String) async throws -> MachineVolume {
        let volume: MachineVolume
        do {
            volume = try MachineVolume.named(name, in: await store.volumes())
        } catch {
            throw ServiceError.volumeRefused(error)
        }
        if let refusal = volume.refusal {
            throw ServiceError.volumeRefused(.volume(refusal, volume: volume.name, format: volume.format))
        }
        return volume
    }

    // A request's volume as its UUID, nil for the startup volume, so that its record outlives a rename.
    func resolvedVolume(of request: MachineRequest) async throws -> String? {
        guard let name = request.volume else { return nil }
        let volume = try await volume(named: name)
        return volume.isStartup ? nil : volume.id
    }

    // The space of the library that holds the machine.
    func libraryVolume(of machine: MachineConfiguration) async throws -> LibraryVolume {
        let volume = await store.volume(of: machine.id)
        return try await storing { try await store.libraryVolume(on: volume?.isStartup == false ? volume?.id : nil) }
    }

    func libraryVolume(on volume: String?) async throws -> LibraryVolume {
        try await storing { try await store.libraryVolume(on: volume) }
    }

    // The bundle is copied onto the volume and read back before it leaves where it was; the volume then needs what
    // each file holds, a clone's data counted again (ADR-0159).
    public func move(
        _ machine: MachineConfiguration, to volume: MachineVolume, progress: @escaping @Sendable (MoveProgress) -> Void
    ) async throws -> MachineMoveResult {
        let from = await store.volume(of: machine.id)
        guard from?.id != volume.id else {
            throw ServiceError.volumeRefused(.sameVolume(machine: machine.name, volume: volume.name))
        }
        let needed = try await storing { try await store.moveSize(of: machine.id) }
        var space = try await libraryVolume(on: volume.isStartup ? nil : volume.id)
        if needed > space.available, await store.settleDeletes(within: Self.deleteWait) {
            space = try await libraryVolume(on: volume.isStartup ? nil : volume.id)
        }
        guard needed <= space.available else {
            throw ServiceError.insufficientSpace(
                needed: needed, available: space.available, volume: volume.name, purpose: .move)
        }
        do {
            try await storing { try await store.move(machine.id, to: volume.id, progress: progress) }
        } catch let filled as VolumeFilled {
            throw ServiceError.volumeFilled(volume: filled.volume, purpose: .move, creation: nil, file: nil)
        }
        _ = try? await writeSSHConfiguration()
        return MachineMoveResult(
            machine: machine.name, from: from?.name ?? "", to: volume.name, copiedBytes: needed,
            note: MacICloud.moveNote(machine, to: volume))
    }

    public nonisolated func spec(for machine: MachineConfiguration) -> VirtualMachineSpec {
        var spec = machine.spec(in: store.bundle(for: machine.id))
        spec.egressLog = egressFolder.map { EgressLogs.file(of: machine.id, in: $0) }
        return spec
    }

    // With a Windows machine's VM generation. Never provisioning: the creation's set-up boot used it (ADR-0080).
    public func startSpec(for machine: MachineConfiguration) async throws -> VirtualMachineSpec {
        spec(for: try await withGeneration(withImageSize(machine)))
    }

    // A growth cut before the image grew never happened; one cut after it happened, and the guest is asked for it
    // (ADR-0088).
    private func withImageSize(_ machine: MachineConfiguration) async throws -> MachineConfiguration {
        guard let size = await store.diskUsage(of: machine.id)?.size,
            var current = try await machines().first(where: { $0.id == machine.id })
        else { return machine }
        let recorded = current
        current.diskSize = size
        if let growth = current.partitionGrowth, growth.diskSize > size {
            current.partitionGrowth = nil
        }
        if size > recorded.diskSize, current.operatingSystem.hasGuestAgent {
            current.partitionGrowth = .pending(size)
        }
        guard current != recorded else { return current }
        try await storing { [current] in try await store.update(current) }
        return current
    }

    // MARK: - VM Generation ID (ADR-0064)

    // The engine gives its guest the VM Generation ID. A machine without one gets one,
    // and one whose bundle is on another volume than it was given on, which a copy, a move or a backup restored
    // elsewhere does, gets a new one: either may run again what ran before.
    private func withGeneration(_ machine: MachineConfiguration) async throws -> MachineConfiguration {
        guard machine.engine == .hypervisor else { return machine }
        let volume = try await storing { try await store.volumeIdentifier(of: machine.id) }
        if let generation = machine.generation, generation.holds(onVolume: volume) { return machine }
        return try await renewGeneration(of: machine, onVolume: volume)
    }

    func renewGeneration(of machine: MachineConfiguration, onVolume volume: String?) async throws
        -> MachineConfiguration
    {
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        current.generation = .random(onVolume: volume)
        try await storing { [current] in try await store.update(current) }
        return current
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

    // The account's password, which the Keychain keeps for signing in (ADR-0034).
    public func password(of machine: MachineConfiguration) throws -> String? {
        try mapStorageErrors { try secrets.secret(for: machine.id.description) }
    }

    public func setPassword(_ password: String, of machine: MachineConfiguration) throws {
        guard machine.operatingSystem != .linux, machine.operatingSystem != .freeBSD else {
            throw ServiceError.invalidSpecification(
                "OSMates signs in to no \(machine.operatingSystem.spoken) machine, so it keeps no password for one. "
                    + "Change the account's password in the guest with passwd.")
        }
        guard !password.isEmpty else { throw ServiceError.invalidSpecification("The password is empty.") }
        try mapStorageErrors { try secrets.store(password, for: machine.id.description) }
    }

    // MARK: - Templates and requests (ADR-0047)

    public nonisolated func template(named id: String) throws -> MachineTemplate {
        guard let template = MachineTemplate.named(id, in: templates) else { throw ServiceError.unknownImage(id) }
        return template
    }

    public nonisolated func template(for request: MachineRequest) throws -> MachineTemplate {
        request.template(from: try template(named: request.image))
    }

    // A client that sends a request unchecked learns of its first error.
    @discardableResult
    public nonisolated func validate(_ request: MachineRequest, restoreImage: RestoreImage? = nil) throws
        -> MachineTemplate
    {
        let template = try template(named: request.image)
        let problems = request.problems(template: template, host: host, restoreImage: restoreImage)
        if let error = problems.first(where: { $0.severity == .error }) {
            if case .checksumRequired = error.reason { throw ServiceError.imageChecksumRequired(offered: nil) }
            throw ServiceError.machineRequestRefused(error)
        }
        try checkShares(request.shares ?? [])
        return request.template(from: template)
    }

    public func latestRestoreImage() async throws -> RestoreImage {
        if let latest, ContinuousClock.now - latest.at < Self.restoreImageLifetime {
            return latest.image
        }
        // The lookup runs in a process of osmatesd's executable (ADR-0068).
        try await gate.allowLaunch()
        do {
            let image = try await restoreImages.latest()
            latest = (image, .now)
            return image
        } catch {
            throw ServiceError.imageUnavailable(String(describing: error))
        }
    }

    static let restoreImageLifetime = Duration.seconds(10 * 60)

    // MARK: - Thumbnails (ADR-0047)

    public func saveThumbnail(_ png: Data, for id: VirtualMachineID) async {
        try? await store.saveThumbnail(png, for: id)
    }

    public func thumbnail(of id: VirtualMachineID) async -> MachineThumbnail? {
        await store.thumbnail(of: id)
    }

    public nonisolated func console(of spec: VirtualMachineSpec, last limit: Int) -> String {
        store.console(of: spec, last: limit)
    }

    public nonisolated func console(of spec: VirtualMachineSpec, from offset: UInt64, limit: Int) -> ConsolePiece {
        store.console(of: spec, from: offset, limit: limit)
    }

    // Writes the seed of a Linux machine again before a boot, with the current guest agent and name servers, and the
    // person's user-data the machine keeps. No seed written again carries a password's hash: a server's first seed,
    // which does, stays as its creation wrote it until its guest has taken the password (ADR-0215).
    public func refreshSeed(of machine: MachineConfiguration) async throws {
        // Imported or installed by hand, it has none: a new instance would change the person's system (ADR-0204).
        guard machine.operatingSystem == .linux, !machine.takesAgentFromDisc, machine.seedHoldsPassword != true else {
            return
        }
        let userData = try await storing { try await store.userData(of: machine.id) }
        guard let seed = seed(for: machine, userData: userData) else { return }
        try await storing { try await store.writeSeed(seed, for: machine.id) }
    }

    // A set-up boot or an installation gave the guest its password, so a seed that carried the hash is written again
    // without it; a running machine keeps reading the seed it started with (ADR-0215).
    func dropPasswordHash(of machine: MachineConfiguration) async {
        guard machine.operatingSystem == .linux, machine.account.hasPassword == true else { return }
        try? await refreshSeed(of: machine)
    }

    // The desktop is the one of the template the machine's image names, so a seed written again keeps it (ADR-0136).
    // Only a template's creation seals, so a seed written again never does (ADR-0162). A clone is a new instance, whose
    // cloud-init would set the locale again over what its guest has now, so only the machine made has it (ADR-0165).
    // The creation's seed alone takes the password's hash; every seed written again keeps an account given a password
    // unlocked, without it (ADR-0215).
    func seed(
        for machine: MachineConfiguration, userData: GuestUserData?, passwordHash: String? = nil,
        sealing: Bool = false
    ) -> CloudInitSeed? {
        guard machine.operatingSystem == .linux, let macAddress = machine.network?.macAddress else { return nil }
        let template = machine.source.flatMap { MachineTemplate.named($0.image, in: templates) }
        // The instance stays the same, so cloud-init does not set the machine up again.
        return CloudInitSeed(
            instanceID: machine.id.description.lowercased(),
            hostname: machine.hostName,
            user: machine.account.user,
            uid: hostUserID,
            authorizedKeys: machine.account.authorizedKeys,
            macAddress: macAddress,
            nameservers: hostNetwork.nameservers(),
            personsUserData: userData,
            desktop: template?.desktop,
            sealsTemplate: sealing,
            locale: machine.origin == nil ? machine.source?.linuxLocale : nil,
            // An image with a fixed list of locales holds them in packages, as Fedora Cloud does (ADR-0165).
            generatesLocale: template?.localeLanguages == nil,
            console: LinuxCreationPlan(engine: machine.engine, host: host).console,
            password: passwordHash.map(LinuxPassword.hash) ?? (machine.account.hasPassword == true ? .kept : nil),
            adminGroup: template?.adminGroup,
            refusesSSHPasswords: template?.source == .diskImage
        )
    }

    private func cloneSeed(for clone: MachineConfiguration) -> MachineSeed? {
        switch clone.operatingSystem {
        case .linux: seed(for: clone, userData: nil).map(MachineSeed.cloudInit)
        case .freeBSD: freeBSDSeed(for: clone).map(MachineSeed.nuageinit)
        case .macOS, .windows: nil
        }
    }

    // nuageinit reads it at the image's first boot alone, so a clone of a machine that started has it for nothing
    // (ADR-0207).
    func freeBSDSeed(for machine: MachineConfiguration) -> NuageinitSeed? {
        guard machine.operatingSystem == .freeBSD, machine.network != nil else { return nil }
        return NuageinitSeed(
            instanceID: machine.id.description.lowercased(), hostname: machine.hostName, user: machine.account.user,
            authorizedKeys: machine.account.authorizedKeys, nameservers: hostNetwork.nameservers())
    }

    // The first answer of a library machine's guest agent; true when this one was it (ADR-0090).
    public func recordFirstAgentAnswer(of id: VirtualMachineID, at date: Date = .now) async throws -> Bool {
        guard var current = try await machines().first(where: { $0.id == id }), current.firstAgentAnswer == nil else {
            return false
        }
        current.firstAgentAnswer = date
        // The guest's first boot has taken the password its first seed carried (ADR-0215).
        let tookPassword = current.seedHoldsPassword == true
        current.seedHoldsPassword = nil
        try await storing { [current] in try await store.update(current) }
        if tookPassword {
            await dropPasswordHash(of: current)
        }
        return true
    }

    // What the macOS guest agent reported and Software Update listed, as the watch read them (ADR-0133).
    public func recordMacOS(_ record: MacOSRecord, of id: VirtualMachineID) async throws {
        guard var current = try await machines().first(where: { $0.id == id }), current.macOS != record,
            current.operatingSystem == .macOS, !current.isEphemeral
        else { return }
        current.macOS = record
        try await storing { [current] in try await store.update(current) }
    }

    // The guest took the host name it was left to take after a clone or a change (ADR-0156, ADR-0235).
    public func recordGuestHostName(_ hostName: String, of id: VirtualMachineID) async throws {
        guard var current = try await machines().first(where: { $0.id == id }), current.guestHostName == hostName
        else { return }
        current.guestHostName = nil
        try await storing { [current] in try await store.update(current) }
    }

    // An imported machine's empty account name, once, which its ssh block then names (ADR-0117).
    public func recordAccountUser(_ user: String, of id: VirtualMachineID) async throws {
        guard var current = try await machines().first(where: { $0.id == id }), current.account.user.isEmpty else {
            return
        }
        current.account.user = user
        try await storing { [current] in try await store.update(current) }
        _ = try? await writeSSHConfiguration()
    }

    // Whether its agent answered in the run that ends or starts, for its first-run tools: a macOS machine's share or an
    // imported Windows or Linux machine's disc (ADR-0093 point 13, ADR-0117, ADR-0147).
    public func recordAgentAnsweredInLastRun(_ answered: Bool, of id: VirtualMachineID) async throws {
        guard var current = try await machines().first(where: { $0.id == id }),
            current.agentAnsweredInLastRun != answered
        else { return }
        current.agentAnsweredInLastRun = answered
        try await storing { [current] in try await store.update(current) }
    }

    // At a start, once the start's snapshot is taken or found not needed (ADR-0094).
    public func recordBuild(of id: VirtualMachineID) async throws {
        guard var current = try await machines().first(where: { $0.id == id }), recordsBuild(in: &current) else {
            return
        }
        try await storing { [current] in try await store.update(current) }
    }

    // Whether it changed the machine; an ephemeral machine records none.
    func recordsBuild(in machine: inout MachineConfiguration) -> Bool {
        guard let appBuild, !machine.isEphemeral, machine.lastBuild?.isIdentical(to: appBuild) != true else {
            return false
        }
        machine.lastBuild = appBuild
        return true
    }

    public func delete(_ machine: MachineConfiguration) async throws {
        try await storing { try await store.delete(machine.id) }
        try? secrets.removeSecret(for: machine.id.description)
        _ = try? await writeSSHConfiguration()
    }

    // OSMates' own folders, which no share may hold or be inside: the machines' disks, the images new machines start
    // from (ADR-0043), OSMates' ssh_config (ADR-0056), the disc clones of spec files' machines (ADR-0152) and its
    // Application Support and Caches folders (ADR-0098).
    // Every volume's library among them (ADR-0159), and every folder of the image cache (ADR-0068).
    public nonisolated var protectedFolders: [URL] {
        store.libraryFolders() + [images.directory] + (imageCache?.folders() ?? [])
            + [store.sshConfiguration.deletingLastPathComponent(), specFileDiscClones] + protecting
    }

    private nonisolated var ownFolders: [URL] {
        store.libraryFolders() + [store.sshConfiguration.deletingLastPathComponent(), specFileDiscClones] + protecting
    }

    // MARK: - The image cache's folder (ADR-0068)

    public nonisolated func imageCacheStatus(movingJob: JobID?) -> ImageCacheStatus? {
        imageCache?.status(movingJob: movingJob)
    }

    // The cache is held against every use while its images move; no share of any machine may hold the folder.
    public func moveImageCache(
        _ request: ImageCacheMoveRequest, progress: @escaping @Sendable (MoveProgress) -> Void
    ) async throws -> ImageCacheMoveResult {
        guard let imageCache else { throw ServiceError.invalidInput("This osmatesd keeps its image cache in place.") }
        let configurations = try await machines() + (await store.offlineMachines()).map(\.configuration)
        let shares = configurations.flatMap { machine in
            machine.shares.map { (folder: $0.folder, machine: machine.name) }
        }
        try await images.beginMove()
        do {
            let result = try await imageCache.move(
                to: request.folder, forbidden: ownFolders, shares: shares, progress: progress)
            await images.endMove()
            return result
        } catch {
            await images.endMove()
            throw error
        }
    }

    public nonisolated func checkShares(_ shares: [SharedFolder]) throws {
        do {
            try SharedFolder.validate(shares, outside: protectedFolders)
        } catch let error as SharedFolderError {
            throw ServiceError.invalidShare(error.description)
        }
    }

    // A shut-down machine's disc, by its path alone: osmatesd opens nothing, so macOS asks nothing; the next start's
    // worker opens and checks the file itself (ADR-0152).
    public nonisolated func checkDisc(_ disc: URL) throws {
        do {
            try DiscDrive.check(disc)
        } catch {
            throw ServiceError.invalidSpecification(error.description)
        }
        if protectedFolders.contains(where: { SharedFolder.overlap(disc, $0) }) {
            throw ServiceError.discUnavailable(disc: DiscFile.name(of: disc), reason: .protected)
        }
    }

    // Virtualization.framework reads a clone of the disc in the machine's bundle, which another volume cannot hold, so
    // the next start would leave the drive empty (ADR-0152).
    func checkDiscVolume(_ disc: URL, engine: VirtualMachineEngineKind, machineOn volume: String?) async throws {
        guard await copiesDisc(disc, engine: engine, machineOn: volume) else { return }
        throw ServiceError.discUnavailable(disc: DiscFile.name(of: disc), reason: .otherVolume)
    }

    func copiesDisc(_ disc: URL, engine: VirtualMachineEngineKind, machineOn volume: String?) async -> Bool {
        guard engine == .virtualization else { return false }
        return await !store.isOnLibraryVolume(disc, on: volume)
    }

    public func checkDiscVolume(_ disc: URL, for machine: MachineConfiguration) async throws {
        let volume = await store.volume(of: machine.id)
        try await checkDiscVolume(
            disc, engine: machine.engine, machineOn: volume?.isStartup == false ? volume?.id : nil)
    }

    // A machine whose disk was never written has nothing to boot but its disc, and neither has a Linux machine whose
    // disk gives the firmware no program to start, as an installation that stopped before its boot loader leaves it.
    // A disk the check cannot read starts as before (ADR-0204).
    public func startsFromDisc(_ machine: MachineConfiguration) async -> Bool {
        guard let usage = await store.diskUsage(of: machine.id) else { return false }
        if usage.allocated == 0 { return true }
        guard machine.operatingSystem == .linux else { return false }
        return await store.rootDiskHoldsLoader(of: machine.id) == false
    }

    // The ISO a machine installed by hand was made from, by its name (ADR-0204).
    public nonisolated func installerName(of machine: MachineConfiguration) -> String? {
        guard machine.source?.image == MachineTemplate.linuxISOID else { return nil }
        return machine.source?.location
    }

    // Not beside the disc, where a share of its volume lets the guest swap the clone before Virtualization.framework
    // opens it: the bundle's `discs`, else a spec file's machine's own folder in OSMates' caches (ADR-0152).
    public nonisolated func discClones(of id: VirtualMachineID, lock: URL?) -> URL {
        guard let lock else { return specFileDiscClones.appending(path: id.description, directoryHint: .isDirectory) }
        return MachineBundle(url: lock.deletingLastPathComponent()).discs
    }

    // OSMates' own discs of a machine, in its bundle or its creation's: the installation's answer disc and media and
    // the guest tools disc, which a required drive opens inside the library (ADR-0152).
    public nonisolated func ownDiscs(of id: VirtualMachineID) -> [URL] {
        let staging = store.stagingBundle(for: id)
        return [staging.answerFile, staging.installationMedia, staging.agentDisc, store.bundle(for: id).agentDisc]
    }

    // The machine's copy of an ISO in drive 1, the one disc of the person's that a drive opens inside the library
    // (ADR-0204).
    public nonisolated func copiedDisc(in spec: VirtualMachineSpec) -> URL? {
        guard let disc = spec.discDrives?.first?.disc, store.bundle(for: spec.id).holdsCopiedDisc(disc) else {
            return nil
        }
        return disc
    }

    public nonisolated func bundle(of machine: MachineConfiguration) -> MachineBundle {
        store.bundle(for: machine.id)
    }

    // Nil when the machine has no workspace (ADR-0082).
    public func recordWorkspace(_ record: WorkspaceRecord?, of machine: MachineConfiguration) async throws {
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        current.workspace = record
        try await storing { try await store.update(current) }
    }

    // Only while the machine still has the push `id`'s workspace.
    public func updateWorkspace(
        _ id: UUID, of machine: MachineConfiguration, _ change: @Sendable (inout WorkspaceRecord) -> Void
    ) async throws {
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        guard var record = current.workspace, record.id == id else {
            throw ServiceError.workspaceRefused("\(machine.name)'s workspace was replaced or forgotten meanwhile.")
        }
        change(&record)
        current.workspace = record
        try await storing { try await store.update(current) }
    }

    // A change osmatesd has checked, and the machine's worker has applied if it runs. Returns the machine as recorded.
    @discardableResult
    public func record(_ change: MachineSettingChange, for machine: MachineConfiguration) async throws
        -> MachineConfiguration
    {
        if case .rename(let name, let hostName) = change {
            return try await rename(machine, name: name, hostName: hostName)
        }
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        // Neither outlives its run, so neither has a login to start at (ADR-0123 point 1).
        if case .startsAtLogin(true) = change {
            if current.isEphemeral {
                throw ServiceError.invalidInput(StartAtLogin.temporaryRefusal)
            }
            if current.owner != nil {
                throw ServiceError.invalidInput(StartAtLogin.ownedRefusal)
            }
        }
        if case .watchdog(true) = change, current.isEphemeral {
            throw ServiceError.invalidInput(Watchdog.temporaryRefusal)
        }
        let bundle = store.bundle(for: current.id)
        let copied = current.disc.flatMap { bundle.holdsCopiedDisc($0) ? $0 : nil }
        change.apply(to: &current)
        do {
            try current.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        // A key turned off is erased, so that one turned on again is a new key (ADR-0199).
        if case .securityKey(false) = change {
            try await storing { [id = current.id] in try await store.removeSecurityKey(of: id) }
        }
        try await storing { [current] in try await store.update(current) }
        // The copy is OSMates' own, so the disc that takes its place, or an eject, frees its room (ADR-0204).
        if let copied, current.disc != copied {
            await store.discardCopiedDisc(copied)
        }
        return current
    }

    // A new name, or host name, held while it is written so that no other rename or creation takes it meanwhile. A
    // Linux guest takes a new host name at its next start, through its seed and its agent; ssh reaches it by the new
    // one at once (ADR-0235 points 4, 8 and 9).
    private func rename(_ machine: MachineConfiguration, name: String?, hostName: String?) async throws
        -> MachineConfiguration
    {
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        let names = MachineNames(
            name: name.map(MachineName.normalized) ?? current.name, hostName: hostName ?? current.hostName)
        if name != nil, let problem = MachineName.problem(of: names.name) {
            throw ServiceError.invalidMachineName(MachineRequestProblem(.name, .name(problem)))
        }
        if hostName != nil {
            try Self.checkHostName(names.hostName, windowsFromISO: false)
        }
        let index = try await nameIndex()
        if let (field, entry) = index.conflict(with: names, besides: current.id) {
            let text = field == .name ? names.name : names.hostName
            if case .creation = entry.holder { throw ServiceError.creationExists(text, interrupted: false) }
            throw ServiceError.machineExists(text)
        }
        reservedNames.append(names)
        defer { releaseNames(names) }
        let hostNameChanged = names.hostName != current.hostName
        current.name = names.name
        current.hostName = names.hostName
        if hostNameChanged, current.operatingSystem == .linux {
            current.guestHostName = names.hostName
        }
        do {
            try current.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        try await storing { [current] in try await store.update(current) }
        if hostNameChanged {
            try? await refreshSeed(of: current)
            _ = try? await writeSSHConfiguration()
        }
        return current
    }

    // The USB devices the machine attaches again when they come back, as its worker last had them (ADR-0191).
    @discardableResult
    public func rememberUSB(_ keys: [USBDeviceKey], for machine: MachineConfiguration) async throws
        -> MachineConfiguration
    {
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        let kept = Array(keys.suffix(USBDeviceKey.mostRemembered))
        guard (current.usbDevices ?? []) != kept else { return current }
        current.usbDevices = kept.isEmpty ? nil : kept
        try await storing { [current] in try await store.update(current) }
        return current
    }

    // MARK: - Limits (ADR-0079)

    public nonisolated func resourceLimits(of machine: MachineConfiguration) -> ResourceLimits {
        ResourceLimits(of: machine, host: host)
    }

    // Before a clone or a start: a bundle from another Mac, or a request a newer rule refuses.
    public nonisolated func checkLimits(of machine: MachineConfiguration) throws {
        do {
            try resourceLimits(of: machine).check(cpuCount: machine.cpuCount, memorySize: machine.memorySize)
        } catch {
            throw ServiceError.settingOutOfRange("\(machine.name): \(error)")
        }
    }

    // Before a macOS machine starts or a revert boots it: Virtualization.framework's answer for the bundle's hardware
    // model. A file it cannot read as one is left to the worker, which checks again (ADR-0132).
    public func checkHardware(of machine: MachineConfiguration) async throws {
        guard machine.operatingSystem == .macOS,
            await restoreImages.runs(hardwareModelAt: store.bundle(for: machine.id).hardwareModel) == false
        else { return }
        let installedOn = machine.source?.installedOn
        log(
            "\(machine.id): macOS \(hostBuild ?? "unknown") does not run its hardware model, installed on macOS "
                + (installedOn ?? "unknown"))
        throw ServiceError.hardwareModelUnsupported(
            machine: machine.name, installedOn: installedOn, runningOn: hostBuild)
    }

    // MARK: - Clones (ADR-0033)

    // A clone of `source`, from `files` when they hold a snapshot of it. It keeps the source's system, account,
    // password, shares and processor (ADR-0096), and gets a new identity: identifier, name, MAC address and machine
    // identifier, which a macOS clone keeps with `keepsIdentifier` (ADR-0176). A clone of `snapshot` has the snapshot's
    // disk size and the growth its guest had yet to make then (ADR-0088). It keeps the disc, a memory snapshot's own,
    // unless `keepsDisc` is false or an agent makes it (ADR-0152), and remembers no USB device (ADR-0191).
    // `staging` writes `files` from a running source, which it holds, so it runs once the clone is checked and its name
    // held (ADR-0053).
    public func clone(
        _ source: MachineConfiguration, files: SnapshotFiles?, snapshot: SnapshotRecord?, as name: String,
        hostName: String? = nil, isEphemeral: Bool,
        owner: MachineOwner?, ownedByRun: Bool = false, clipboard: ClipboardSharing? = nil,
        shares: [SharedFolder]? = nil, creator: String? = nil,
        preset: MachinePreset? = nil, recording: RecordingSetting? = nil, muted: Bool? = nil,
        egress: EgressPolicy? = nil, keepsDisc: Bool = true, keepsIdentifier: Bool = false,
        sharesSourceAccess: Bool = false, staging: (@Sendable () async throws -> Void)? = nil
    ) async throws -> MachineConfiguration {
        if keepsIdentifier {
            try checkIdentifier(of: source)
        }
        // A Linux clone's seed carries the bundle's guest agent.
        if source.operatingSystem == .linux {
            try await gate.allowLaunch()
        }
        var clone = source
        clone.creator = creator
        clone.clipboard = clipboard ?? source.clipboard
        clone.shares = shares ?? source.shares
        clone.preset = preset
        if preset?.takesDragAndDrop == false {
            clone.dragAndDrop = false
        }
        // An agent's clone of a recorded machine is recorded too (ADR-0101 point 2).
        clone.recording = recording.map { $0 == .off ? nil : $0 } ?? source.recording
        // A clone is never wider than its source by default (ADR-0086).
        clone.egress = (egress ?? source.egress).flatMap { $0 == .open ? nil : $0 }
        // A device goes to one machine at a time, so a clone remembers none of its source's (ADR-0191).
        clone.usbDevices = nil
        // The camera is the person's choice for one machine, so a clone has none on (ADR-0198).
        clone.camera = nil
        // The microphone is off on every clone, and an agent's clone is muted (ADR-0099, ADR-0144).
        if source.takesSound {
            let quiet = muted ?? (creator != nil || (source.sound ?? .quiet).muted)
            clone.sound = Self.newSound(muted: quiet)
        }
        // The person's clones and throwaway runs keep it, so a CI runner's base can carry it; agents' never get it
        // (ADR-0109).
        clone.keepsMacAwake = creator == nil ? source.keepsMacAwake : nil
        // Starting at login is the person's choice for one machine (ADR-0123 point 1), and what its guest heard of
        // reverts and restarts is the source's (ADR-0131).
        clone.startsAtLogin = nil
        clone.guestNotice = nil
        // The watchdog is the person's choice for one machine too (ADR-0158).
        clone.watchdog = nil
        // A copy of a security key would sign in as it does, so a clone starts with none, its setting off (ADR-0199).
        clone.securityKey = nil
        // A workspace belongs to the machine it was pushed to (ADR-0082).
        clone.workspace = nil
        // Only the grants made for clones too, whoever clones, with their placeholders and ends; none where the clone's
        // runs would be direct (ADR-0160 point 4).
        let keepsGrants = preset?.keepsCredentialGrants != false && clone.egressPolicy.filtersRuns(on: clone.engine)
        let grants = keepsGrants ? source.grants.filter(\.includesClones) : []
        clone.credentials = grants.isEmpty ? nil : grants
        // A clone is a new PC, without the import's disc (ADR-0117); a Linux one gets a seed, whose account needs a
        // name (ADR-0147 point 2). Its origin makes a clone of Linux installed by hand a plain machine too (ADR-0204).
        if source.takesAgentFromDisc, source.operatingSystem == .linux, clone.account.user.isEmpty {
            clone.account.user = defaultUser
        }
        clone.imported = nil
        // A source whose guest never took its password has none to give: the hash stays in its seed, as the user-data
        // stays behind, and a clone's seed never carries one (ADR-0215).
        if source.seedHoldsPassword == true {
            clone.account.hasPassword = nil
        }
        clone.seedHoldsPassword = nil
        clone.id = VirtualMachineID()
        let names = try await self.names(name, hostName: hostName, system: source.operatingSystem, besides: clone.id)
        clone.name = names.name
        clone.hostName = names.hostName
        // A guest without cloud-init keeps its source's host name until its agent sets the clone's (ADR-0156).
        let installer = source.source.flatMap { MachineTemplate.named($0.image, in: templates) }?.installer
        clone.guestHostName = installer == nil ? nil : names.hostName
        clone.createdAt = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
        clone.isEphemeral = isEphemeral
        // A throwaway clone takes no automatic snapshots; another keeps its source's policy (ADR-0079).
        clone.snapshotPolicy = isEphemeral ? .none : source.snapshotPolicy
        clone.owner = owner
        clone.ownedByRun = ownedByRun ? true : nil
        // A Mac port serves one machine at a time (ADR-0084).
        clone.forwards = nil
        // A template's clone is a machine, which records the template as it is now (ADR-0161).
        clone.templateSince = nil
        clone.origin = MachineOrigin(
            machine: source.id, name: source.name, snapshot: snapshot?.name, templateSince: source.templateSince,
            keptIdentifier: keepsIdentifier ? true : nil, sharesAccess: sharesSourceAccess ? true : nil)
        if let snapshot {
            clone.diskSize = snapshot.hardware.diskSize
            clone.partitionGrowth = snapshot.partitionGrowth
            // The snapshot's firmware.fd, when it holds one, goes into the clone (ADR-0172).
            if await store.snapshotHoldsFirmware(snapshot.id, of: source.id) {
                clone.firmware = snapshot.firmware
            }
            // The guest's drivers are the snapshot's (ADR-0114).
            clone.windowsDrivers = snapshot.windowsDrivers
            clone.windowsDriversUndone = nil
            if snapshot.includesMemory {
                clone.disc = snapshot.disc
            }
        }
        // The source's copy of an ISO stays in its bundle, where the clone's drive may not open it (ADR-0204).
        if !keepsDisc || creator != nil || clone.disc.map(store.bundle(for: source.id).holdsCopiedDisc) == true {
            clone.disc = nil
        }
        // A clone of a snapshot holds the state the snapshot keeps, as after a revert (ADR-0094).
        clone.lastBuild = isEphemeral ? nil : (snapshot == nil ? source.lastBuild : appBuild)
        // Its agent reports the snapshot's macOS at its first start (ADR-0133).
        clone.macOS = isEphemeral || snapshot != nil ? nil : source.macOS
        // A clone is another machine that may run again what its source ran (ADR-0064).
        clone.generation = source.generation.map { .random(onVolume: $0.volume) }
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
        try checkLimits(of: clone)
        try await reserve(names)
        defer { releaseNames(names) }
        try await staging?()
        // A clone is a new instance: the person's user-data, which its source ran, stays behind (ADR-0090).
        try await storing {
            try await stagingBundle { outOfBackups in
                _ = try await store.clone(
                    clone, from: source.id, files: files, seed: cloneSeed(for: clone), outOfBackups: outOfBackups)
            }
        }
        if let password = try password(of: source) {
            try mapStorageErrors { try secrets.store(password, for: clone.id.description) }
        }
        await joinedLibrary(clone)
        return clone
    }

    // Only a macOS machine's identifier is Xcode's provisioning UDID, and one that never started has none to keep
    // (ADR-0176).
    private func checkIdentifier(of source: MachineConfiguration) throws {
        guard source.operatingSystem == .macOS else {
            throw ServiceError.identifierNotKept(source.name, reason: .notMacOS)
        }
        guard store.machineIdentifier(of: source.id) != nil else {
            throw ServiceError.identifierNotKept(source.name, reason: .notMadeYet)
        }
    }

    // A bundle's machine identifier, read without waiting, for the turn that takes a macOS place (ADR-0176).
    public nonisolated func machineIdentifier(of id: VirtualMachineID) -> Data? {
        store.machineIdentifier(of: id)
    }

    // MARK: - Templates (ADR-0161)

    // A template never starts, so it has no login to start at.
    public func makeTemplate(_ machine: MachineConfiguration, at date: Date = .now) async throws
        -> MachineConfiguration
    {
        try await updating(machine) { current in
            current.templateSince = MachineConfiguration.wholeSeconds(date)
            current.startsAtLogin = nil
        }
    }

    public func removeTemplate(_ machine: MachineConfiguration) async throws -> MachineConfiguration {
        try await updating(machine) { $0.templateSince = nil }
    }

    // MARK: - Pulled templates (ADR-0186)

    // The names stay the pull's until they are released, so that no machine takes them while the image comes. A name
    // without a host name takes one made from it.
    public func reserveNames(_ name: String, hostName: String? = nil, system: GuestOperatingSystem) async throws
        -> MachineNames
    {
        let names = try await self.names(name, hostName: hostName, system: system)
        try await reserve(names)
        return names
    }

    public func releaseNames(_ names: MachineNames) {
        if let index = reservedNames.firstIndex(of: names) {
            reservedNames.remove(at: index)
        }
    }

    // The startup volume's library takes `needed` more bytes, once deletes under way gave their space back.
    public func checkRoomForPull(_ needed: UInt64) async throws {
        var space = try await libraryVolume(on: nil)
        if needed > space.available, await store.settleDeletes(within: Self.deleteWait) {
            space = try await libraryVolume(on: nil)
        }
        guard needed <= space.available else {
            throw ServiceError.insufficientSpace(
                needed: needed, available: space.available, volume: space.name, purpose: .creation)
        }
    }

    public func joinedPulledTemplate(_ template: MachineConfiguration) async {
        await joinedLibrary(template)
    }

    private func updating(_ machine: MachineConfiguration, _ change: (inout MachineConfiguration) -> Void)
        async throws -> MachineConfiguration
    {
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        change(&current)
        try await storing { [current] in try await store.update(current) }
        return current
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

    // MARK: - SSH (ADR-0056)

    public nonisolated var sshConfiguration: URL { store.sshConfiguration }

    // The key exists as soon as the machine does, so ssh-keygen does not run while ssh waits for its ProxyCommand.
    // Neither step fails the operation; the next connection makes what is missing.
    func joinedLibrary(_ machine: MachineConfiguration) async {
        _ = try? await sshKey(of: machine)
        _ = try? await writeSSHConfiguration()
    }

    // Its comment names the host name the machine had when it was made (ADR-0235).
    public func sshKey(of machine: MachineConfiguration) async throws -> SSHPublicKey {
        try await storing { try await store.sshKey(for: machine.id, name: machine.hostName) }
    }

    // A pin that cannot be read refuses ssh until the person renews it.
    public func pinnedHostKeys(of machine: MachineConfiguration) async throws -> [SSHPublicKey]? {
        do {
            return try await store.pinnedHostKeys(for: machine.id)
        } catch {
            throw ServiceError.sshHostKeysUnreadable(machine: machine.name, reason: String(describing: error))
        }
    }

    public func pin(_ keys: [SSHPublicKey], for machine: MachineConfiguration) async throws {
        try await storing {
            try await store.pinHostKeys(keys, alias: SSHConfiguration.alias(of: machine.id), for: machine.id)
        }
    }

    // OSMates' ssh_config for the library as it is now, the person's configuration read again, with each machine's
    // names. Writes reach the store one after another, and one a newer write overtook is dropped, so the file never
    // goes back to an older library.
    @discardableResult
    public func writeSSHConfiguration() async throws -> [VirtualMachineID: SSHNames] {
        sshWrites += 1
        let write = sshWrites
        let machines = try await machines()
        let patterns = await personSSH.hostPatterns()
        var names: [VirtualMachineID: SSHNames] = [:]
        let entries = machines.map { machine in
            let served = SSHHostNames.names(for: machine, taken: patterns, reserved: reservedHostNames)
            names[machine.id] = served
            let bundle = store.bundle(for: machine.id)
            return SSHHostEntry(
                names: served, id: machine.id, user: machine.account.user, identity: bundle.sshIdentity,
                knownHosts: bundle.sshKnownHosts)
        }
        guard write == sshWrites else { return names }
        let text = SSHConfiguration.text(for: entries, command: sshCommand)
        let previous = sshWriting
        let writing = Task { [store] in
            _ = await previous?.result
            try await store.writeSSHConfiguration(text)
        }
        sshWriting = writing
        try await storing { try await writing.value }
        if write > servedSSH.write {
            servedSSH = (write, names)
        }
        return names
    }

    // The names OSMates' file serves for `machines`. The person's configuration is read again, and the file written
    // again when that changes a name.
    public func sshNames(of machines: [MachineConfiguration]) async -> [VirtualMachineID: SSHNames] {
        let patterns = await personSSH.hostPatterns()
        let changed = machines.contains { machine in
            servedSSH.names[machine.id]
                != SSHHostNames.names(for: machine, taken: patterns, reserved: reservedHostNames)
        }
        if changed {
            _ = try? await writeSSHConfiguration()
        }
        return servedSSH.names
    }

    // MARK: - Suspensions (ADR-0064)

    public func suspension(of machine: MachineConfiguration) async -> HeldSuspension? {
        do {
            return try await store.suspension(of: machine.id).map(HeldSuspension.saved)
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    public func discardSuspension(of machine: MachineConfiguration) async throws {
        try await storing { try await store.discardSuspension(of: machine.id) }
    }

    // MARK: - After an update (ADR-0093)

    // One that cannot be read is no mark: the machine stays as it is.
    public func afterUpdate(of machine: MachineConfiguration) async -> AfterUpdate? {
        try? await store.afterUpdate(of: machine.id)
    }

    public func setAfterUpdate(_ afterUpdate: AfterUpdate, of machine: MachineConfiguration) async throws {
        try await storing { try await store.setAfterUpdate(afterUpdate, of: machine.id) }
    }

    public func removeAfterUpdate(of machine: MachineConfiguration) async {
        try? await store.removeAfterUpdate(of: machine.id)
    }

    // The bytes the library's volume has for important use, which suspends take.
    public func room() async -> UInt64 {
        (try? await store.libraryVolume().available) ?? 0
    }

    // What the room warning reads, the quantity the pause reads (ADR-0110 point 7).
    public func freeSpace() async throws -> VolumeSpace {
        try await storing { try await store.libraryFreeSpace() }
    }

    // MARK: - Disk images in pieces (ADR-0053)

    public func diskUsage(of machine: MachineConfiguration) async -> DiskUsage? {
        var usage = await store.diskUsage(of: machine.id)
        usage?.volumeAvailable = try? await libraryVolume(of: machine).available
        return usage
    }

    public func space(of machine: MachineConfiguration) async -> MachineSpace? {
        await store.space(of: machine.id)
    }

    // The disks an import brought, disk 2 and on (ADR-0147 point 7).
    public func dataDiskUsage(of machine: MachineConfiguration) async -> [DataDiskUsage]? {
        guard let disks = machine.dataDisks, !disks.isEmpty else { return nil }
        return await store.dataDiskUsage(of: machine.id, disks)
    }

    // MARK: - Exports (ADR-0147 point 8)

    // A handed file of the person's to write into: a regular file outside the library. osmatesd never opens its path.
    public nonisolated func checkExportDestination(_ destination: HandedFile) throws {
        guard exporter.isRegularFile(destination.handle) else {
            throw ServiceError.invalidSpecification("A disk is exported into a regular file.")
        }
        if store.isInLibrary(destination) {
            throw ServiceError.exportRefused(.intoLibrary)
        }
    }

    public nonisolated func checkExportedDisk(_ disk: Int, of machine: MachineConfiguration) throws {
        let count = 1 + (machine.dataDisks?.count ?? 0)
        guard (1...count).contains(disk) else {
            throw ServiceError.exportRefused(.noDisk(machine: machine.name, disk: disk, disks: count))
        }
    }

    // In the machine's settings turn, which the caller holds.
    public func cloneDiskForExport(of machine: MachineConfiguration, disk: Int, job: JobID) async throws -> FileHandle {
        try checkExportedDisk(disk, of: machine)
        return try await storing { try await store.cloneDiskForExport(of: machine.id, disk: disk, job: job) }
    }

    // The destination takes a file of the disk's size, or for qcow2 of what it writes, and has room for it before it
    // is emptied; a volume that fills meanwhile is `volumeFilled` (ADR-0147 point 8).
    public func exportDisk(
        _ clone: FileHandle, of machine: MachineConfiguration, as request: DiskExportRequest,
        into destination: HandedFile, progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> DiskExportResult {
        let volume: ExportVolume
        let measured: (size: UInt64, needed: UInt64)
        do {
            volume = try exporter.volume(of: destination.handle)
            measured = try exporter.measure(clone, format: request.format, keepsHoles: volume.keepsHoles)
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
        let length = request.format == .raw ? measured.size : measured.needed
        if let largest = volume.largestFile, length > largest {
            throw ServiceError.exportRefused(.tooLargeForVolume(size: length, volume: volume.name))
        }
        guard measured.needed <= volume.available else {
            throw ServiceError.insufficientSpace(
                needed: measured.needed, available: volume.available, volume: volume.name, purpose: .export)
        }
        do {
            try exporter.empty(destination.handle)
        } catch {
            throw ServiceError.storageFailed("The file to export into cannot be emptied: \(error)")
        }
        let written: UInt64
        do {
            written = try await exporter.write(
                clone, format: request.format, into: destination.handle, progress: progress)
        } catch let filled as VolumeFilled {
            throw ServiceError.volumeFilled(volume: filled.volume, purpose: .export, creation: nil, file: nil)
        } catch let error as ServiceError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
        return DiskExportResult(
            machine: machine.name, disk: request.disk, format: request.format, virtualSize: measured.size,
            written: written)
    }

    // MARK: - Backups (ADR-0124)

    public nonisolated var backsUpMachines: Bool { settings.backsUpMachines }

    // Documents' operations can clear the exclusion (CFURL.h), so each start sets it again while backups are off. With
    // them on, an exclusion the person set on one bundle stays. Every bundle is tried before the first failure throws.
    public func applyBackupSettingAtStart() async throws {
        try await storing {
            try await switchingBackups { [store, settings] in
                guard !settings.backsUpMachines else { return }
                try await store.keepBundles(outOfBackups: true)
            }
        }
    }

    // Every bundle, the person's own exclusions included.
    public func setMachineBackups(included: Bool) async throws {
        try await storing {
            try await switchingBackups { [store, settings] in
                settings.setBacksUpMachines(included)
                try await store.keepBundles(outOfBackups: !included)
            }
        }
    }

    private func switchingBackups(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let previous = backupSwitch
        let staging = Array(bundlesStaging.values)
        let switching = Task {
            await previous?.value
            for bundle in staging { await bundle.value }
            try await operation()
        }
        backupSwitch = Task { _ = await switching.result }
        try await switching.value
    }

    // `operation` makes a staging bundle out of backups or not, as the setting is once no switch runs.
    func stagingBundle<Result: Sendable>(
        _ operation: (_ outOfBackups: Bool) async throws -> Result
    ) async throws -> Result {
        while let switching = backupSwitch {
            await switching.value
            if backupSwitch == switching { break }
        }
        let key = UUID()
        let (staged, end) = AsyncStream<Never>.makeStream()
        bundlesStaging[key] = Task { for await _ in staged {} }
        defer {
            end.finish()
            bundlesStaging[key] = nil
        }
        return try await operation(!settings.backsUpMachines)
    }

    public func layout(of machine: MachineConfiguration) async throws -> DiskLayout {
        try await storing { try await store.layout(of: machine.id) }
    }

    // Once the volume has room for the units with data and a margin; returns the new image's layout too.
    public func compactDisk(of machine: MachineConfiguration, progress: @escaping @Sendable (Double) -> Void)
        async throws -> (compaction: DiskCompaction, layout: DiskLayout)
    {
        let clock = ContinuousClock()
        let started = clock.now
        let before = try await layout(of: machine)
        let needed = before.spaceToCompact
        var volume = try await libraryVolume(of: machine)
        if volume.available < needed, await store.settleDeletes(within: Self.deleteWait) {
            volume = try await libraryVolume(of: machine)
        }
        guard volume.available >= needed else {
            throw ServiceError.insufficientSpace(
                needed: needed, available: volume.available, volume: volume.name, purpose: .compaction)
        }
        let total = before.compactedSize
        let written = try await storing {
            try await store.compactDisk(of: machine.id) { copied in
                progress(total == 0 ? 1 : min(Double(copied) / Double(total), 1))
            }
        }
        let after = try await layout(of: machine)
        let compaction = DiskCompaction(
            extentsBefore: before.extents, extentsAfter: after.extents, bytesWritten: written,
            elapsed: Milliseconds(clock.now - started))
        return (compaction, after)
    }

    // MARK: - Disk growth (ADR-0088)

    // config.json first and put back when the image did not grow, so that a cut growth happened or did not.
    public func growDisk(
        of machine: MachineConfiguration, to size: UInt64, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> (result: DiskGrowthResult, machine: MachineConfiguration) {
        let clock = ContinuousClock()
        let started = clock.now
        guard let current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        let kind: DiskGrowth.Kind
        do {
            kind = try DiskGrowth.validate(current: current.diskSize, requested: size)
        } catch {
            throw ServiceError.diskNotGrowable(current.name, error)
        }
        var grown = current
        // FreeBSD's file system grows when the person runs growfs; no agent is asked (ADR-0207).
        grown.partitionGrowth = current.operatingSystem.hasGuestAgent ? .pending(size) : nil
        if kind == .askGuestAgain {
            try await storing { [grown] in try await store.update(grown) }
            let result = DiskGrowthResult(
                before: size, after: size, askedGuestAgain: true, elapsed: Milliseconds(clock.now - started))
            return (result, grown)
        }
        let plan = try await storing { [current] in
            do {
                return try await store.growthPlan(of: current.id, to: size, system: current.operatingSystem)
            } catch let problem as DiskLayoutProblem {
                throw Self.refusal(problem, of: current.name)
            }
        }
        try await checkRoom(.diskGrowth, for: current, needing: size - min(size, plan.current) + plan.hostWrites)
        grown.diskSize = size
        try await storing { [grown] in try await store.update(grown) }
        do {
            try await storing { try await store.growDisk(of: current.id, plan, progress: progress) }
        } catch {
            try? await store.update(current)
            throw error
        }
        let result = DiskGrowthResult(
            before: current.diskSize, after: size, movedRecovery: plan.macOS?.move.map { _ in plan.hostWrites },
            askedGuestAgain: false, elapsed: Milliseconds(clock.now - started))
        return (result, grown)
    }

    private static func refusal(_ problem: DiskLayoutProblem, of name: String) -> ServiceError {
        switch problem {
        case .volumeCannotClone(let volume): .diskGrowthNeedsClones(name, volume: volume)
        default: .diskLayoutNotGrowable(name, reason: problem.description)
        }
    }

    // A pass's end, which stands until another set's; a set a revert took away is the record's again (ADR-0114).
    public func recordWindowsDrivers(_ record: WindowsDriverRecord, of id: VirtualMachineID) async throws {
        guard var current = try await machines().first(where: { $0.id == id }) else { return }
        current.windowsDrivers = record
        current.windowsDriversUndone = nil
        try await storing { [current] in try await store.update(current) }
    }

    // What a Linux guest's 3D driver needs from the machine's next start, in a creation's staged machine too, whose
    // set-up boot is the first to learn it; false where nothing changed, or for a machine from a spec file
    // (ADR-0193 point 7).
    public func recordFourKiBPages(_ fourKiB: Bool, of id: VirtualMachineID) async throws -> Bool {
        let value: Bool? = fourKiB ? true : nil
        if var current = try await machines().first(where: { $0.id == id }) {
            guard current.fourKiBPages != value else { return false }
            current.fourKiBPages = value
            try await storing { [current] in try await store.update(current) }
            return true
        }
        guard var staged = try? await storing({ try await store.stagedConfiguration(of: id) }),
            staged.fourKiBPages != value
        else { return false }
        staged.fourKiBPages = value
        try await storing { [staged] in try await store.updateStaged(staged) }
        return true
    }

    // Only for the growth still pending; returns whether a later start tries again.
    public func recordPartitionGrowth(_ outcome: PartitionGrowthOutcome, of id: VirtualMachineID, expected: UInt64)
        async throws -> Bool
    {
        guard var current = try await machines().first(where: { $0.id == id }),
            let pending = current.partitionGrowth, pending.diskSize == expected
        else { return false }
        current.partitionGrowth = pending.recording(outcome)
        try await storing { [current] in try await store.update(current) }
        return current.partitionGrowth?.retries ?? false
    }

    // MARK: - Firmware (ADR-0172)

    // What a creation gets: Debian trixie's newest EDK2 with Secure Boot, or the newest the cache holds offline.
    public func newestFirmware() async throws -> UEFIFirmware {
        try await fetching { try await images.firmware(.edk2SecureBoot) }
    }

    // A listing of the image cache alone.
    public func offeredFirmware() async -> UEFIFirmware? {
        await images.cachedFirmware(.edk2SecureBoot)
    }

    public func firmwareFile(_ file: URL) async throws -> FirmwareFile {
        try await storing { try await store.firmwareFile(file) }
    }

    public func firmwareRecord(of firmware: UEFIFirmware) async throws -> FirmwareRecord {
        FirmwareRecord(version: firmware.version, sha256: try await firmwareFile(firmware.code).sha256)
    }

    public func firmwareCode(of machine: MachineConfiguration) async throws -> FirmwareFile {
        try await firmwareFile(store.bundle(for: machine.id).firmwareCode)
    }

    // The machine's nvram.bin and the build's template, read from their headers.
    public func variableStoreLayouts(of machine: MachineConfiguration, template: URL) async throws
        -> (machine: FirmwareVariableStore.Layout, template: FirmwareVariableStore.Layout)
    {
        try await storing {
            (
                try await store.variableStoreLayout(of: store.bundle(for: machine.id).variableStore),
                try await store.variableStoreLayout(of: template)
            )
        }
    }

    // A stopped machine's firmware.fd becomes the build's code; `recordFirmware` records it in config.json.
    public func replaceFirmware(of machine: MachineConfiguration, with firmware: UEFIFirmware) async throws {
        try await storing { try await store.replaceFirmware(of: machine.id, with: firmware.code) }
    }

    #if DEBUG
        // The Debug build's switch on a stopped clone: its variable store first, then the record (ADR-0193 point 11).
        public func setDeveloperSecureBoot(_ on: Bool, of machine: MachineConfiguration) async throws {
            try await storing { try await store.setSecureBootEnable(on, of: machine.id) }
        }
    #endif

    public func recordFirmware(_ record: FirmwareRecord, of machine: MachineConfiguration) async throws
        -> MachineConfiguration
    {
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        guard current.firmware != record else { return current }
        current.firmware = record
        try await storing { [current] in try await store.update(current) }
        return current
    }

    func mapStorageErrors<Result>(_ operation: () throws -> Result) throws -> Result {
        do {
            return try operation()
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

    // A copy or a download that filled the volume, which the creation resumes from once there is room (ADR-0104).
    func resumable<Result: Sendable>(
        _ creation: MachineCreation, file: InstallationFileKind?, _ operation: () async throws -> Result
    ) async throws -> Result {
        do {
            return try await operation()
        } catch let filled as VolumeFilled {
            throw ServiceError.volumeFilled(
                volume: filled.volume, purpose: .creation, creation: creation.name, file: file)
        }
    }

    func storing<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        try await mapping(operation, to: ServiceError.storageFailed)
    }

    // A handed file that cannot be read or copied.
    func examining<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        try await mapping(operation, to: ServiceError.mediaUnreadable)
    }

    func fetching<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        try await mapping(operation, to: ServiceError.imageUnavailable)
    }

    // A cancelled creation stops as cancelled, not as failed.
    private func mapping<Result: Sendable>(
        _ operation: () async throws -> Result, to failure: (String) -> ServiceError
    ) async throws -> Result {
        do {
            return try await operation()
        } catch let error as ServiceError {
            throw error
        } catch let problem as VolumeProblem {
            throw ServiceError.volumeRefused(problem)
        } catch let error as VolumeFilled {
            throw error
        } catch let error as DiskImageFileNeeded {
            throw error
        } catch let problem as WindowsMediaProblem {
            throw problem
        } catch let problem as RestoreImageProblem {
            throw problem
        } catch let error as CancellationError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw failure(String(describing: error))
        }
    }
}
