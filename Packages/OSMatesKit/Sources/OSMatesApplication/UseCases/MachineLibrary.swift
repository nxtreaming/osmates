import Foundation
import OSMatesDomain

public actor MachineLibrary {
    public let catalog: [GuestImage]
    public nonisolated let templates: [MachineTemplate]
    public nonisolated let host: HostCapacity
    private let store: any MachineStore
    private let images: any ImageProvider
    private let restoreImages: any RestoreImageCatalog
    private let secrets: any SecretStore
    private let hostNetwork: any HostNetwork
    private let bundleLock: any BundleLock
    // Whether machine bundles go into backups, osmatesd's setting (ADR-0124).
    private let settings: any LibrarySettings
    // What a Windows machine's region, keyboards and time zone start from (ADR-0115).
    private let hostLocale: any HostLocaleSource
    // Reads another app's machine in a process of its own (ADR-0117), and writes a disk into a file of the person's
    // (ADR-0147).
    private let importer: any MachineImporter
    private let exporter: any DiskExporter
    private let hostXcode: any HostXcode
    // A switch waits for the switch before it and for staging bundles under way, and a staging bundle for a switch.
    private var backupSwitch: Task<Void, Never>?
    private var bundlesStaging: [UUID: Task<Void, Never>] = [:]
    private let defaultUser: String
    // The Mac user's ID, which new Linux machines' accounts get, so that they own the Mac user's files in a share
    // (ADR-0082).
    private let hostUserID: UInt32?
    // The Mac's macOS build, which a suspension that does not load names (ADR-0104) and a macOS machine records at its
    // installation (ADR-0132).
    nonisolated let hostBuild: String?
    // The build of OSMates that runs osmatesd, which each library machine records (ADR-0094).
    private let appBuild: AppBuild?
    // The CLI ssh runs as its ProxyCommand, the person's ssh configuration, and the names the Mac answers to.
    private let sshCommand: URL
    private let personSSH: any PersonSSHConfiguration
    private let reservedHostNames: Set<String>
    private var sshWrites = 0
    private var sshWriting: Task<Void, any Error>?
    private var servedSSH: (write: Int, names: [VirtualMachineID: SSHNames]) = (0, [:])
    // A name from its check until a creation's record holds it, or while a clone is made.
    private var reservedNames: Set<String> = []
    // An imported system UUID from its check until its creation's record holds it, with that import's name: two
    // imports of one machine started together would share a staging bundle (ADR-0117).
    private var reservedIdentifiers: [VirtualMachineID: String] = [:]
    private var latest: (image: RestoreImage, at: ContinuousClock.Instant)?
    private var downloadSizes: [URL: UInt64] = [:]
    // The digest each disk image download of a creation fetches, whose partial file a delete removes (ADR-0090).
    private var downloads: [VirtualMachineID: FileDigest] = [:]
    // The snapshots reverts go to, which retention and deletion leave alone until the revert ends (ADR-0079).
    private var revertTargets: Set<UUID> = []
    // An outdated osmatesd takes no file from its replaced bundle (ADR-0093 point 5).
    private let gate: UpdateGate
    // OSMates' own folders, the audit trail's among them (ADR-0098 point 12).
    private let protecting: [URL]
    // HostRoom.toRun, which Debug defaults can override to simulate a shortfall (ADR-0104).
    private let roomToRun: @Sendable () -> UInt64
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

    // A machine whose volume is not attached is named in the refusal, so that nothing of it is made again elsewhere
    // (ADR-0159).
    public func machine(named name: String) async throws -> MachineConfiguration {
        let machines = try await machines()
        guard let machine = machines.first(where: { Self.names($0, name) }) else {
            if let offline = await store.offlineMachines().first(where: { Self.names($0.configuration, name) }) {
                throw ServiceError.machineOffline(machine: offline.configuration.name, volume: offline.volume)
            }
            throw ServiceError.noSuchMachine(name)
        }
        return machine
    }

    private static func names(_ machine: MachineConfiguration, _ name: String) -> Bool {
        machine.name == name || machine.id.description.caseInsensitiveCompare(name) == .orderedSame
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
    private func resolvedVolume(of request: MachineRequest) async throws -> String? {
        guard let name = request.volume else { return nil }
        let volume = try await volume(named: name)
        return volume.isStartup ? nil : volume.id
    }

    // The space of the library that holds the machine.
    private func libraryVolume(of machine: MachineConfiguration) async throws -> LibraryVolume {
        let volume = await store.volume(of: machine.id)
        return try await storing { try await store.libraryVolume(on: volume?.isStartup == false ? volume?.id : nil) }
    }

    private func libraryVolume(on volume: String?) async throws -> LibraryVolume {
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

    private func renewGeneration(of machine: MachineConfiguration, onVolume volume: String?) async throws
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
                "\(machine.operatingSystem.spoken) machines from the library sign in with SSH keys.")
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

    // MARK: - Creations (ADR-0047)

    public func creations() async throws -> [MachineCreation] {
        try await storing { try await store.creations() }
    }

    public func creation(named name: String) async throws -> MachineCreation? {
        try await creations().first {
            $0.name == name || $0.id.description.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    // Checks the request, its name and the space it needs, then records the creation, with its password in the
    // Keychain and its user-data in the staging bundle, before anything is downloaded or copied. A disk image by URL
    // without a checksum is refused with the checksum file found beside it (ADR-0090). A Windows ISO is read first, and
    // what Windows installs resolved from it and the Mac, with the product key in the Keychain (ADR-0115).
    public func beginCreation(_ request: MachineRequest, source: HandedSource?) async throws -> MachineCreation {
        // The system an import's survey finds names its template (ADR-0147 point 1).
        if MachineTemplate.isImport(request.image) {
            return try await beginImport(request, source: source)
        }
        let candidate = try template(named: request.image)
        guard source.map({ $0.file != nil }) ?? true else {
            throw ServiceError.invalidSpecification("\(candidate.title) is made from one file.")
        }
        let file = source?.file
        if let file, candidate.source == .diskImage, store.isInLibrary(file) {
            throw ServiceError.importRefused(.librarySource)
        }
        var request = request
        request.installationFileName = file?.name
        request.volume = try await resolvedVolume(of: request)
        let template: MachineTemplate
        do {
            template = try validate(request)
        } catch ServiceError.imageChecksumRequired(offered: nil) {
            guard let url = request.imageURL else { throw ServiceError.imageChecksumRequired(offered: nil) }
            throw ServiceError.imageChecksumRequired(offered: await images.offeredChecksum(for: url))
        }
        if file != nil, template.source == .cloudImage {
            throw ServiceError.invalidSpecification("\(template.title) is made from its image, not from a file.")
        }
        var windowsSetup: WindowsSetup?
        if template.system == .windows, let file {
            windowsSetup = try await resolveWindows(request, media: try await windowsMedia(of: file, name: file.name))
        }
        let macOSLocale = template.system == .macOS ? try await resolveMacOSLocale(request) : nil
        // Refused before anything is recorded; the Xcode boot reads the app again (ADR-0179).
        if template.setsUpXcode {
            _ = try await xcodeApp(of: request)
        }
        let linuxLocale =
            template.system == .linux && template.takesLocale
            ? try await resolveLinuxLocale(request, languages: template.localeLanguages) : nil
        try await reserve(request.name)
        defer { reservedNames.remove(request.name) }
        var info: InstallationFileInfo?
        if let file {
            info = InstallationFileInfo(name: file.name, size: try await examining { try await store.size(of: file) })
        }
        try await checkSpace(
            template, diskSize: request.diskSize, file: info, imageURL: request.imageURL, checksum: request.checksum,
            volume: request.volume)
        let creation = MachineCreation(
            request: request, phase: file == nil ? .download : .copy,
            installationFile: info.map { InstallationFileRecord(name: $0.name, size: $0.size) },
            windowsSetup: windowsSetup, macOSLocale: macOSLocale, linuxLocale: linuxLocale)
        try await storing {
            try await stagingBundle { outOfBackups in
                try await store.beginCreation(creation, outOfBackups: outOfBackups)
            }
        }
        do {
            if let userData = request.userData {
                try await store.writeUserData(userData, for: creation.id)
            }
            if let password = request.password, !password.isEmpty {
                try secrets.store(password, for: creation.id.description)
            }
            if windowsSetup?.usesProductKey == true, let key = request.productKey.flatMap(WindowsProductKey.normalized)
            {
                try secrets.store(key, for: Self.productKeyItem(of: creation.id))
            }
        } catch {
            await store.discardStaged(creation.id)
            try? secrets.removeSecret(for: creation.id.description)
            throw ServiceError.storageFailed(String(describing: error))
        }
        return creation
    }

    // The person's product key until the machine joins the library or the creation goes.
    static func productKeyItem(of id: VirtualMachineID) -> String {
        "\(id.description).product-key"
    }

    // In osmatesd's third child, through the descriptor, once the update gate allows a launch (ADR-0093 point 5).
    private func windowsMedia(of file: HandedFile, name: String, creation: String? = nil) async throws -> WindowsMedia {
        try await gate.allowLaunch()
        let reading = try await examining { try await images.windowsMedia(of: file) }
        do {
            return try reading.result()
        } catch {
            throw ServiceError.installationMediaRefused(creation: creation, file: name, error)
        }
    }

    // An agent's machine gets the US keyboard alone (ADR-0077 point 4).
    private func resolveWindows(_ request: MachineRequest, media: WindowsMedia) async throws -> WindowsSetup {
        do {
            return try WindowsSetup.resolve(
                request.windows ?? WindowsChoices(), locale: request.locale ?? LocaleChoices(),
                productKey: request.productKey, media: media, host: await hostLocale.current(),
                forAgent: request.creator != nil)
        } catch {
            throw error.problems.first.map(ServiceError.machineRequestRefused)
                ?? ServiceError.invalidSpecification("The Windows choices cannot be installed from this ISO.")
        }
    }

    // The Mac's values for what the request leaves out, once, so that a Resume does not follow a Mac that moved; the
    // request keeps what was given (ADR-0125).
    private func resolveMacOSLocale(_ request: MachineRequest) async throws -> MacOSLocale {
        do {
            return try MacOSLocale.resolve(
                request.locale, host: await hostLocale.current(),
                installed: await hostLocale.installedKeyboardLayouts(),
                forAgent: request.creator != nil)
        } catch {
            throw error.problems.first.map(ServiceError.machineRequestRefused)
                ?? ServiceError.invalidSpecification("macOS cannot take these languages, region, keyboards and zone.")
        }
    }

    // The same for a Linux machine's cloud-init, within the locales of an image that cannot generate others (ADR-0165).
    private func resolveLinuxLocale(_ request: MachineRequest, languages: [String]?) async throws -> LinuxLocale {
        do {
            return try LinuxLocale.resolve(
                request.locale, host: await hostLocale.current(), forAgent: request.creator != nil,
                languages: languages)
        } catch {
            throw error.problems.first.map(ServiceError.machineRequestRefused)
                ?? ServiceError.invalidSpecification("Linux cannot take these language, region, keyboards and zone.")
        }
    }

    public func update(_ creation: MachineCreation) async throws {
        try await storing { try await store.updateCreation(creation) }
    }

    // Copies a handed file into the staging bundle, once the volume has the space for it.
    public func receiveInstallationFile(
        _ file: HandedFile, for creation: MachineCreation, progress: @escaping ImageProgress
    ) async throws -> MachineCreation {
        let template = try template(named: creation.request.image)
        var creation = creation
        // A file handed again installs the same edition and language, from wherever it holds them (ADR-0115).
        if template.system == .windows, let setup = creation.windowsSetup {
            let media = try await windowsMedia(of: file, name: file.name, creation: creation.name)
            guard let located = setup.located(in: media) else {
                throw ServiceError.installationMediaRefused(
                    creation: creation.name, file: file.name,
                    .lacksEdition(setup.imageEditionID, language: setup.language))
            }
            creation.windowsSetup = located
        }
        let size = try await examining { try await store.size(of: file) }
        try await checkSpace(
            template, diskSize: creation.request.diskSize, file: InstallationFileInfo(name: file.name, size: size),
            volume: creation.request.volume)
        creation.phase = .copy
        creation.mediaStaged = false
        creation.installationFile = InstallationFileRecord(name: file.name, size: size)
        creation.request.installationFileName = file.name
        try await update(creation)
        let bundle = store.stagingBundle(for: creation.id)
        progress(.copyingInstallationFile(copied: 0, total: size))
        try await resumable(creation, file: installationFileKind(of: creation)) {
            try await examining {
                try await store.receive(
                    file, at: template.system == .windows ? bundle.installationMedia : bundle.restoreImage
                ) { copied, total in
                    progress(.copyingInstallationFile(copied: copied, total: total))
                }
            }
        }
        creation.mediaStaged = true
        creation.phase = .download
        try await update(creation)
        return creation
    }

    // A Linux machine from its cloud image, or from a disk image handed over as `media` or named by URL, which joins
    // the library. Its disk takes the image's size when the request's is smaller, and the space check runs again
    // with it (ADR-0090).
    public func finishLinuxCreation(
        _ creation: MachineCreation, media: HandedFile? = nil, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        let template = try template(for: creation.request)
        var creation = creation
        let base: BaseImage
        let source: ImageSource
        if template.source == .diskImage {
            (creation, base) = try await diskImage(creation, file: media, template: template, progress: progress)
            source = ImageSource(
                image: template.id, digest: base.digest.description,
                location: creation.request.imageURL.map(ImageURL.shown) ?? creation.installationFile?.name,
                format: base.info.format, virtualSize: base.info.virtualSize)
        } else {
            (base, source) = try await cloudImage(of: creation, template: template, progress: progress)
        }
        progress(.finishing)
        let (machine, seed) = try await linuxMachine(for: creation, template: template, base: base, source: source)
        let plan = LinuxCreationPlan(engine: machine.engine)
        var firmware: UEFIFirmware?
        if let package = plan.firmware {
            firmware = try await fetching { try await images.firmware(package) }
        }
        // The seed carries the guest agent of the bundle.
        try await gate.allowLaunch()
        try await storing {
            try await store.stage(machine, rootDiskFrom: base.url, seed: .cloudInit(seed), firmware: firmware)
        }
        try await storing { try await store.commitStaged(machine.id) }
        downloads[creation.id] = nil
        await joinedLibrary(machine)
        return machine
    }

    // A FreeBSD machine from its cloud image on the engine, with the engine's firmware and nuageinit's seed, which the
    // image reads at its first boot; it carries no guest agent (ADR-0207).
    public func finishFreeBSDCreation(_ creation: MachineCreation, progress: @escaping ImageProgress) async throws
        -> MachineConfiguration
    {
        let template = try template(for: creation.request)
        guard template.system == .freeBSD else {
            throw ServiceError.invalidSpecification("\(template.title) is not FreeBSD.")
        }
        let (base, source) = try await cloudImage(of: creation, template: template, progress: progress)
        progress(.finishing)
        var machine = try newMachine(for: creation, template: template)
        if let size = base.info.virtualSize {
            machine.diskSize = max(machine.diskSize, MachineRequest.diskSize(forImage: size))
        }
        try await checkSpace(
            template, diskSize: machine.diskSize, file: nil, imageInfo: base.info, cached: true,
            volume: creation.request.volume)
        machine.source = source
        guard let seed = freeBSDSeed(for: machine) else {
            throw ServiceError.invalidSpecification("A machine from an image needs a network.")
        }
        let firmware = try await fetching { try await images.firmware(.edk2) }
        try await gate.allowLaunch()
        try await storing {
            try await store.stage(machine, rootDiskFrom: base.url, seed: .nuageinit(seed), firmware: firmware)
        }
        try await storing { try await store.commitStaged(machine.id) }
        downloads[creation.id] = nil
        await joinedLibrary(machine)
        return machine
    }

    // No seed: a live system's or the installed system's cloud-init would apply it to the person's system; the agent
    // comes from the OSMATES disc (ADR-0204).
    public func finishLinuxISOCreation(_ creation: MachineCreation) async throws -> MachineConfiguration {
        let template = try template(for: creation.request)
        guard template.needsDisc, let disc = creation.request.disc else {
            throw ServiceError.invalidSpecification("\(template.title) is not installed from an ISO by hand.")
        }
        try checkDisc(disc)
        var machine = try newMachine(for: creation, template: template)
        try await checkSpace(
            template, diskSize: machine.diskSize, file: nil, fileIsStaged: false, volume: creation.request.volume)
        machine.disc = disc
        machine.source = ImageSource(image: template.id, location: DiscFile.name(of: disc))
        // The OSMATES disc carries the bundle's guest agent.
        try await gate.allowLaunch()
        try await storing { try await store.stageInstalledByHand(machine) }
        try await storing { try await store.commitStaged(machine.id) }
        await joinedLibrary(machine)
        return machine
    }

    // A desktop machine, or a template, in its staging bundle, and the spec of its set-up boot, which installs the
    // desktop or seals the template, and turns the machine off. The machine's image is the catalog's template, so that
    // its seed has the desktop (ADR-0136); only this seed seals (ADR-0162).
    public func stageLinuxSetUp(_ creation: MachineCreation, progress: @escaping ImageProgress) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        let template = try template(named: creation.request.image)
        let (base, source) = try await cloudImage(of: creation, template: template, progress: progress)
        let (machine, seed) = try await linuxMachine(for: creation, template: template, base: base, source: source)
        var creation = creation
        creation.phase = .install
        try await update(creation)
        try await gate.allowLaunch()
        // A set-up boot's template runs on Virtualization.framework alone (ADR-0187).
        try await storing {
            try await store.stage(machine, rootDiskFrom: base.url, seed: .cloudInit(seed), firmware: nil)
        }
        var install = machine.spec(in: store.stagingBundle(for: machine.id))
        install.suspension = nil
        return (creation, machine, install)
    }

    // The root disk alone in the installation boot, since the installer writes /dev/vda; the answers come from the
    // machine's seed, and the worker types what the installer asks on the console, when it asks (ADR-0156, ADR-0173).
    public func stageLinuxInstall(_ creation: MachineCreation, progress: @escaping ImageProgress) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        let template = try template(named: creation.request.image)
        guard let installer = template.installer else {
            throw ServiceError.invalidSpecification("\(template.title) is not installed from an ISO.")
        }
        let (base, source) = try await cloudImage(of: creation, template: template, progress: progress)
        var machine = try newMachine(for: creation, template: template)
        try await checkSpace(
            template, diskSize: machine.diskSize, file: nil, fileIsStaged: creation.mediaStaged,
            volume: creation.request.volume)
        machine.source = source
        machine.source?.linuxLocale = creation.linuxLocale
        guard let seed = seed(for: machine, userData: nil) else {
            throw ServiceError.invalidSpecification("A machine from an image needs a network.")
        }
        let answers: InstallerAnswers
        let input: ConsoleInput?
        switch installer {
        case .omarchy:
            let rootPassword = OmarchyAnswers.newPassword()
            answers = .omarchy(
                OmarchyAnswers(
                    hostname: machine.name, user: machine.account.user, uid: hostUserID,
                    authorizedKeys: machine.account.authorizedKeys, diskSize: machine.diskSize,
                    rootPasswordHash: SHA512Crypt.hash(rootPassword),
                    userPasswordHash: SHA512Crypt.hash(OmarchyAnswers.newPassword())))
            input = .signIn(OmarchyAnswers.signIn(hostname: machine.name, rootPassword: rootPassword))
        case .ubuntuServer:
            answers = .subiquity(AutoinstallAnswers(seed: seed))
            input = .answer(AutoinstallAnswers.confirmation)
        case .fedoraServer:
            answers = .anaconda(KickstartAnswers(seed: seed, product: .fedoraServer))
            input = nil
        case .fedoraWorkstation:
            answers = .anaconda(KickstartAnswers(seed: seed, product: .fedoraWorkstation))
            input = nil
        case .centOSStream:
            answers = .anaconda(KickstartAnswers(seed: seed, product: .centOSStream))
            input = nil
        case .openSUSELeap:
            answers = .agama(AgamaAnswers(seed: seed))
            input = nil
        }
        var creation = creation
        creation.phase = .install
        try await update(creation)
        // The answer disc and the seed carry the guest agent of the bundle.
        try await gate.allowLaunch()
        let bundle = try await storing {
            try await store.stageLinuxInstall(machine, media: base.url, answers: answers, seed: seed)
        }
        // A resumed installation reuses the staged ISO, so its space check leaves the copy out.
        if !creation.mediaStaged {
            creation.mediaStaged = true
            try await update(creation)
        }
        var install = machine.spec(in: bundle)
        install.suspension = nil
        install.disks = install.disks.filter { $0.image != bundle.seed }
        install.discDrives = [
            DiscDrive(disc: bundle.installationMedia, isRequired: true),
            DiscDrive(disc: bundle.answerFile, isRequired: true),
        ]
        install.consoleInput = input
        return (creation, machine, install)
    }

    // The template's catalog image from the cache, downloaded first when it is not there.
    private func cloudImage(
        of creation: MachineCreation, template: MachineTemplate, progress: @escaping ImageProgress
    ) async throws -> (BaseImage, ImageSource) {
        guard let image = catalog.first(where: { $0.id == template.image }) else {
            throw ServiceError.unknownImage(template.image)
        }
        let limit = try await room(for: template, machineOn: creation.request.volume)
        let base = try await resumable(creation, file: nil) {
            try await fetching { try await images.baseImage(of: image, limit: limit, progress: progress) }
        }
        return (
            base, ImageSource(image: template.id, digest: base.digest.description, virtualSize: base.info.virtualSize)
        )
    }

    private func linuxMachine(
        for creation: MachineCreation, template: MachineTemplate, base: BaseImage, source: ImageSource
    ) async throws -> (MachineConfiguration, CloudInitSeed) {
        var machine = try newMachine(for: creation, template: template)
        if let size = base.info.virtualSize {
            machine.diskSize = max(machine.diskSize, MachineRequest.diskSize(forImage: size))
        }
        try await checkSpace(
            template, diskSize: machine.diskSize, file: nil, imageInfo: base.info, cached: true,
            volume: creation.request.volume)
        machine.source = source
        machine.source?.linuxLocale = creation.linuxLocale
        // OSMates' own engine starts Linux without Secure Boot, which the request's check refused to ask for.
        if LinuxCreationPlan(engine: machine.engine).setsSecureBoot {
            do {
                machine.secureBoot = try LinuxSecureBoot.forNewMachine(
                    requested: creation.request.secureBoot, signers: base.info.loaderSigners,
                    loader: base.info.bootLoader)
            } catch {
                throw ServiceError.secureBootNeedsSignedLoader(loader: base.info.bootLoader)
            }
        }
        let userData = try await storing { try await store.userData(of: creation.id) }
        guard let seed = seed(for: machine, userData: userData, sealing: template.becomesTemplate) else {
            throw ServiceError.invalidSpecification("A machine from an image needs a network.")
        }
        return (machine, seed)
    }

    // A download resolves its digest once and records it, so that a resume fetches no checksum file again; a handed
    // file is hashed and unpacked through its descriptor, and its creation stays `copy` until the cache has it.
    private func diskImage(
        _ creation: MachineCreation, file: HandedFile?, template: MachineTemplate, progress: @escaping ImageProgress
    ) async throws -> (MachineCreation, BaseImage) {
        var creation = creation
        let limit = try await room(for: template, machineOn: creation.request.volume)
        if let url = creation.request.imageURL {
            guard let checksum = creation.request.checksum else {
                throw ServiceError.imageChecksumRequired(offered: await images.offeredChecksum(for: url))
            }
            let digest: FileDigest
            if let recorded = creation.imageDigest {
                digest = recorded
            } else {
                digest = try await fetching { try await images.resolveDigest(checksum, image: url) }
                creation.imageDigest = digest
                try await update(creation)
            }
            downloads[creation.id] = digest
            let base = try await resumable(creation, file: nil) {
                try await fetching {
                    try await images.diskImage(
                        .download(url, checksum: checksum), file: nil, digest: digest, limit: limit, progress: progress)
                }
            }
            return (creation, base)
        }
        let name = creation.installationFile?.name ?? creation.request.installationFileName ?? creation.name
        var known = creation.mediaStaged ? creation.imageDigest : nil
        if file == nil, let digest = known, await !images.isCached(digest) {
            // The cache lost the unpacked image, as when it was cleared: the creation needs its file again.
            known = nil
            creation.mediaStaged = false
            creation.phase = .copy
            try await update(creation)
        }
        guard file != nil || known != nil else {
            throw ServiceError.installationFileNeeded(file: name, creation: creation.name, kind: .diskImage)
        }
        let base: BaseImage
        do {
            base = try await resumable(creation, file: .diskImage) {
                try await examining {
                    try await images.diskImage(
                        .file(name: name), file: file, digest: known, limit: limit, progress: progress)
                }
            }
        } catch let needed as DiskImageFileNeeded {
            throw ServiceError.installationFileNeeded(file: needed.file, creation: creation.name, kind: .diskImage)
        }
        if !creation.mediaStaged || creation.imageDigest != base.digest {
            creation.imageDigest = base.digest
            creation.mediaStaged = true
            creation.phase = .download
            try await update(creation)
        }
        return (creation, base)
    }

    // What a creation's download and unpacked disk may take of the image cache's volume, the startup volume's: the room
    // left once its first boot has its own, when the machine is made there too.
    private func room(for template: MachineTemplate, machineOn volume: String?) async throws -> UInt64 {
        let space = try await libraryVolume(on: nil)
        let firstBoot = volume == nil ? template.installedSize : 0
        return space.available - min(space.available, firstBoot)
    }

    // What the unpacker reads of a handed disk image, before a creation (ADR-0090).
    public func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo {
        try await gate.allowLaunch()
        return try await examining { try await images.inspect(file) }
    }

    // A checksum file beside an https image that lists it, for the person to pass.
    public func offeredChecksum(for url: URL) async throws -> URL? {
        try Self.checkImageURL(url)
        return await images.offeredChecksum(for: url)
    }

    // A URL the Mac is asked to fetch from (ADR-0090).
    private static func checkImageURL(_ url: URL) throws {
        do {
            try ImageURL.check(url)
        } catch {
            throw ServiceError.machineRequestRefused(MachineRequestProblem(.image, error))
        }
    }

    // A macOS machine in its staging bundle, and the spec that installs macOS into it from the newest restore image
    // or the IPSW handed over, which the creation copied.
    public func stageMacOS(_ creation: MachineCreation, progress: @escaping ImageProgress) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        let template = try template(named: creation.request.image)
        var creation = creation
        let image: RestoreImage
        let file: URL
        if let handed = creation.installationFile {
            guard creation.mediaStaged else {
                throw ServiceError.installationFileNeeded(file: handed.name, creation: creation.name, kind: .ipsw)
            }
            file = store.stagingBundle(for: creation.id).restoreImage
            do {
                image = try await restoreImages.image(at: file)
            } catch let problem as RestoreImageProblem {
                throw ServiceError.restoreImageRefused(creation: creation.name, file: handed.name, problem)
            } catch {
                throw ServiceError.imageUnavailable("\(handed.name): \(error)")
            }
            creation.restoreImage = image
        } else {
            if let known = creation.restoreImage {
                image = known
            } else {
                image = try await latestRestoreImage()
                creation.restoreImage = image
                try await update(creation)
            }
            file = try await resumable(creation, file: nil) {
                try await fetching { try await images.restoreImage(image, progress: progress) }
            }
        }
        // The record keeps no password: the Keychain does.
        var request = creation.request
        request.password = try password(ofCreation: creation.id)
        try validate(request, restoreImage: image)
        // Setup Assistant asks an image older than macOS 27, which a given value refused above (ADR-0125).
        if !image.providesAccount {
            creation.macOSLocale = nil
        }
        var machine = try newMachine(for: creation, template: template)
        machine.source = ImageSource(
            image: template.id, build: image.build, version: image.version, installedOn: hostBuild,
            macOSLocale: creation.macOSLocale)
        machine.requirements = MachineRequirements(image)
        creation.phase = .install
        try await update(creation)
        let bundle = try await storing { try await store.stage(machine) }
        var install = machine.spec(in: bundle)
        install.suspension = nil
        install.boot = .macOS(
            MacOSBoot(
                hardwareModel: bundle.hardwareModel, auxiliaryStorage: bundle.auxiliaryStorage, restoreImage: file))
        install.network = nil
        // The installer's configuration has no USB controller (ADR-0152).
        install.discDrives = nil
        return (creation, machine, install)
    }

    // Every set-up boot carries the options: macOS reads them on its first boot only, and before 27 never (ADR-0080).
    public func setUpSpec(for creation: MachineCreation, machine: MachineConfiguration) throws -> VirtualMachineSpec? {
        guard creation.restoreImage?.providesAccount == true else { return nil }
        guard let password = try password(ofCreation: creation.id), !password.isEmpty else {
            throw ServiceError.invalidSpecification(MachineRequestProblem(.password, .passwordRequired).description)
        }
        var spec = machine.spec(in: store.stagingBundle(for: creation.id))
        spec.suspension = nil
        spec.discDrives = nil
        spec.provisioning = GuestProvisioning(
            fullName: machine.account.user, user: machine.account.user, password: password,
            enablesRemoteLogin: machine.account.enablesRemoteLogin, locale: creation.macOSLocale)
        return spec
    }

    // The Mac's Xcode as it is now, which the request named when the creation began (ADR-0179).
    public func xcodeApp(of creation: MachineCreation) async throws -> XcodeApp {
        try await xcodeApp(of: creation.request)
    }

    private func xcodeApp(of request: MachineRequest) async throws -> XcodeApp {
        let path = (request.xcode ?? XcodeRequest()).path
        do {
            return try await hostXcode.xcode(at: path)
        } catch let reason as MachineRequestProblem.Reason {
            throw ServiceError.machineRequestRefused(MachineRequestProblem(.xcode, reason))
        }
    }

    // The staged machine as the set-up left it, with Xcode's folder shared read-only for this boot alone and no
    // provisioning, which macOS read at its first boot (ADR-0179).
    public func xcodeSetUpSpec(for creation: MachineCreation, machine: MachineConfiguration, xcode: XcodeApp)
        -> VirtualMachineSpec
    {
        var spec = machine.spec(in: store.stagingBundle(for: creation.id))
        spec.suspension = nil
        spec.discDrives = nil
        spec.provisioning = nil
        spec.shares = (spec.shares ?? []) + [XcodeSetUp.share(of: xcode)]
        return spec
    }

    // Resume then runs the Xcode boot again, never the installation or the set-up.
    public func beginXcodeSetUp(_ creation: MachineCreation) async throws -> MachineCreation {
        var creation = creation
        creation.phase = .xcode
        try await update(creation)
        return creation
    }

    // The Xcode that was copied, which the template and every machine made from it name.
    public func recordXcode(_ xcode: XcodeApp, of id: VirtualMachineID) async throws {
        var machine = try await storing { try await store.stagedConfiguration(of: id) }
        machine.source?.xcode = xcode
        try await storing { [machine] in try await store.updateStaged(machine) }
    }

    // What the guest did not set, of the values its set-up was given, which the staged machine keeps (ADR-0125).
    public func recordSetUp(_ notSet: MacOSLocale.NotSet, of id: VirtualMachineID) async throws {
        var machine = try await storing { try await store.stagedConfiguration(of: id) }
        guard var locale = machine.source?.macOSLocale else { return }
        locale.notSet = locale.notSet(among: notSet)
        machine.source?.macOSLocale = locale
        try await storing { try await store.updateStaged(machine) }
    }

    public func stagedMachine(of creation: MachineCreation) async throws -> MachineConfiguration {
        try await storing { try await store.stagedConfiguration(of: creation.id) }
    }

    // Resume then runs the set-up again without installing again.
    public func beginSetUp(_ creation: MachineCreation) async throws -> MachineCreation {
        var creation = creation
        creation.phase = .setUp
        try await update(creation)
        return creation
    }

    // A Windows machine in its staging bundle beside the installation media it copied, and the spec that runs Setup:
    // the answer disc, which boots it, in the first drive, port 4, and the media in the second, both OSMates' own
    // (ADR-0152).
    public func stageWindows(_ creation: MachineCreation) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        let template = try template(named: creation.request.image)
        guard creation.mediaStaged else {
            throw ServiceError.installationFileNeeded(
                file: creation.installationFile?.name ?? "the ISO image", creation: creation.name, kind: .iso)
        }
        guard let password = try password(ofCreation: creation.id), !password.isEmpty else {
            throw ServiceError.invalidSpecification("A Windows machine needs a password for its account.")
        }
        guard let setup = creation.windowsSetup else {
            throw ServiceError.invalidSpecification("\(creation.name) has no Windows setup recorded.")
        }
        let productKey =
            setup.usesProductKey
            ? try mapStorageErrors {
                try secrets.secret(for: Self.productKeyItem(of: creation.id))
            } : nil
        if setup.usesProductKey, productKey == nil {
            throw ServiceError.invalidSpecification("The product key of \(creation.name) is no longer in the Keychain.")
        }
        let firmware = try await fetching { try await images.firmware(.edk2SecureBoot) }
        // The answer disc carries the bundle's drivers and agent.
        try await gate.allowLaunch()
        var machine = try newMachine(for: creation, template: template)
        machine.source = ImageSource(image: WindowsInstallation.catalogID, build: setup.build, windows: setup)
        // The first logon installs the app's driver set from the answer disc (ADR-0114).
        machine.windowsDrivers = .setup(of: .current)
        machine.firmware = try await firmwareRecord(of: firmware)
        let answers = WindowsAnswerFile(
            computerName: machine.name.uppercased(), user: machine.account.user, password: password,
            scale: machine.display?.scale ?? 1, setup: setup, productKey: productKey)
        // Local time in the zone the answer file installs, at staging, daylight saving included (ADR-0065).
        let clock = setup.clockOffset(at: .now) ?? RealTimeClockOffset(seconds: 0)
        var creation = creation
        creation.phase = .install
        try await update(creation)
        let bundle: MachineBundle
        do {
            bundle = try await storing {
                try await store.stageWindows(machine, firmware: firmware, answerFile: answers, clock: clock)
            }
        } catch let problem as WindowsMediaProblem {
            throw ServiceError.installationMediaRefused(
                creation: creation.name, file: creation.installationFile?.name ?? "the ISO image", problem)
        }
        var install = machine.spec(in: bundle)
        install.suspension = nil
        install.discDrives = [
            DiscDrive(disc: bundle.answerFile, isRequired: true),
            DiscDrive(disc: bundle.installationMedia, isRequired: true),
        ]
        // Setup installs what the media holds, and asks for no account of Microsoft's, without a network.
        install.network = nil
        return (creation, machine, install)
    }

    // An installation starts over on a fresh disk, TPM and variable store, from the files the creation staged.
    public func restage(_ creation: MachineCreation) async throws {
        try await storing { try await store.restageInstall(creation.id) }
    }

    // A handed file that cannot install its system goes with what was staged from it; the creation keeps its name,
    // request and Keychain password, and waits for another file (ADR-0104).
    public func refuseInstallationFile(_ creation: MachineCreation, explanation: Explanation) async {
        try? await store.discardInstallationFile(creation.id)
        var refused = creation
        refused.mediaStaged = false
        refused.phase = .copy
        refused.restoreImage = nil
        refused.failure = explanation
        try? await update(refused)
    }

    public nonisolated func installationFileKind(of creation: MachineCreation) -> InstallationFileKind? {
        guard let template = try? template(named: creation.request.image) else { return nil }
        return switch template.source {
        case .diskImage: .diskImage
        case .cloudImage, .installerDisc: nil
        case .restoreImage: .ipsw
        case .installationMedia: .iso
        case .otherApp: .machine
        }
    }

    public func commitStaged(_ machine: MachineConfiguration) async throws {
        try await storing { try await store.commitStaged(machine.id) }
        try? secrets.removeSecret(for: Self.productKeyItem(of: machine.id))
        await joinedLibrary(machine)
    }

    // A template's creation joins the library as a template once its set-up boot has sealed it (ADR-0162).
    public func commitStagedTemplate(_ id: VirtualMachineID, at date: Date = .now) async throws
        -> MachineConfiguration
    {
        var machine = try await storing { try await store.stagedConfiguration(of: id) }
        machine.templateSince = MachineConfiguration.wholeSeconds(date)
        try await storing { [machine] in try await store.updateStaged(machine) }
        try await storing { try await store.commitStaged(id) }
        await joinedLibrary(machine)
        return machine
    }

    // The machine an installation a previous osmatesd started made.
    public func commitCreation(_ id: VirtualMachineID) async throws -> MachineConfiguration {
        try await storing { try await store.commitStaged(id) }
        try? secrets.removeSecret(for: Self.productKeyItem(of: id))
        guard let machine = try await machines().first(where: { $0.id == id }) else {
            throw ServiceError.unknownMachine(id)
        }
        await joinedLibrary(machine)
        return machine
    }

    // The lock an installation's worker holds on the staging bundle, and the process that holds it (ADR-0063).
    public nonisolated func workerLock(of id: VirtualMachineID) -> URL {
        store.stagingBundle(for: id).workerLock
    }

    // The lock the worker of a library machine holds on its bundle, and its holder (ADR-0093 point 14).
    public nonisolated func machineLock(of id: VirtualMachineID) -> URL {
        store.bundle(for: id).workerLock
    }

    public func holder(of id: VirtualMachineID) async -> WorkerLock? {
        guard let holder = await bundleLock.holder(at: machineLock(of: id)), holder.pid > 0 else { return nil }
        return holder
    }

    public func installWorker(of id: VirtualMachineID) async -> Int32? {
        guard let pid = await bundleLock.holder(at: workerLock(of: id))?.pid, pid > 0 else { return nil }
        return pid
    }

    // A creation's staging bundle goes, its record with it, and its password. False when it had no record, as when
    // the creation joined the library meanwhile, whose password stays the machine's. A delete also removes its disk
    // image download's partial file, unless another creation fetches the same (ADR-0090).
    @discardableResult
    public func discardCreation(_ id: VirtualMachineID, removingPartial: Bool = false) async -> Bool {
        let creations = (try? await store.creations()) ?? []
        let record = creations.first { $0.id == id }
        let digest = downloads.removeValue(forKey: id) ?? record.flatMap(Self.downloadDigest)
        guard await store.discardStaged(id) else { return false }
        try? secrets.removeSecret(for: id.description)
        try? secrets.removeSecret(for: Self.productKeyItem(of: id))
        if removingPartial, let digest,
            !creations.contains(where: { $0.id != id && Self.downloadDigest(of: $0) == digest })
        {
            await images.removePartial(digest)
        }
        return true
    }

    private static func downloadDigest(of creation: MachineCreation) -> FileDigest? {
        guard creation.request.imageURL != nil else { return nil }
        if let digest = creation.imageDigest { return digest }
        if case .digest(let digest) = creation.request.checksum { return digest }
        return nil
    }

    // What a file handed over for a template is, before a creation copies or unpacks it. An IPSW is loaded only from
    // its copy: the framework takes a path, and osmatesd has none to the person's file. A Windows ISO is read, and
    // comes with what its creation would install by default for the person (ADR-0115).
    public func inspect(_ file: HandedFile, for templateID: String) async throws -> InstallationFileInfo {
        let template = try template(named: templateID)
        guard template.source != .cloudImage else {
            throw ServiceError.invalidSpecification("\(template.title) is made from its image, not from a file.")
        }
        var info = InstallationFileInfo(
            name: file.name, size: try await examining { try await store.size(of: file) })
        if template.source == .installerDisc {
            try await gate.allowLaunch()
            info.linuxLoader = try await examining { try await images.installerDisc(of: file) }.bootLoader
            return info
        }
        guard template.system == .windows else { return info }
        try await gate.allowLaunch()
        let reading = try await examining { try await images.windowsMedia(of: file) }
        info.windows = reading
        if let media = reading.media {
            let host = await hostLocale.current()
            info.windowsDefaults = try? WindowsSetup.resolve(
                WindowsChoices(), productKey: nil, media: media, host: host, forAgent: false, requiringKey: false)
        }
        return info
    }

    // A disk image's estimate takes the server's size for a URL, or the file's, until inspection knows what its disk
    // allocates (ADR-0090).
    public func estimate(
        template id: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL? = nil,
        image: DiskImageInfo? = nil, volume: String? = nil
    ) async throws -> StorageEstimate {
        if let imageURL {
            try Self.checkImageURL(imageURL)
        }
        var target: MachineVolume?
        if let volume {
            target = try await self.volume(named: volume)
        }
        return try await estimate(
            template(named: id), diskSize: diskSize, file: file, restoreImage: nil, imageURL: imageURL,
            imageInfo: image, volume: target?.isStartup == false ? target?.id : nil
        ).machine
    }

    // The estimate of the machine's volume, and on another volume the image cache's: what the download and the
    // unpacked image take there, when the cache is on the startup volume (ADR-0159).
    private struct CreationRoom {
        var machine: StorageEstimate
        var cache: StorageEstimate?

        var shortfall: StorageEstimate? {
            [cache, machine].compactMap(\.self).first { !$0.isEnough }
        }
    }

    // A macOS creation without a file downloads `restoreImage`, or else Apple's newest. A download counts only what
    // an earlier attempt did not keep. A disk image unpacks to about four times its download, at most its disk.
    // `fileIsStaged` leaves out the copy of a handed file or an installer's ISO that the staging bundle holds. The
    // download and the unpacked image go to the image cache. On the startup volume they count against the machine's
    // volume; on another one, which gets a copy of the unpacked image, against the cache's when that is the startup
    // volume, and a cache elsewhere stops its download with its volume's name when it fills (ADR-0104, ADR-0159).
    private func estimate(
        _ template: MachineTemplate, diskSize: UInt64, file: InstallationFileInfo?, restoreImage: RestoreImage?,
        fileIsStaged: Bool = false, imageURL: URL? = nil, checksum: ImageChecksum? = nil, digest: FileDigest? = nil,
        imageInfo: DiskImageInfo? = nil, cached: Bool = false, volume target: String? = nil
    ) async throws -> CreationRoom {
        let volume = try await libraryVolume(on: target)
        var download: UInt64 = 0
        let system = template.installedSize
        var mediaCopy = fileIsStaged ? 0 : file?.size ?? 0
        // The unpacked image the cache gains, and the copy another volume takes of one the cache has.
        var unpacked: UInt64 = 0
        var copy: UInt64 = 0
        switch template.source {
        case .diskImage:
            mediaCopy = 0
            var known = digest
            if known == nil, case .digest(let given) = checksum {
                known = given
            }
            var isCached = cached
            if !isCached, let known {
                isCached = await images.isCached(known)
            }
            guard !isCached else {
                copy = imageInfo?.unpackedSize(disk: diskSize) ?? 0
                break
            }
            if let imageURL {
                let size = await downloadSize(of: imageURL) ?? 0
                var kept: UInt64 = 0
                if let known {
                    kept = await images.downloadedPart(of: known)
                }
                download = size - min(size, kept)
                unpacked = (imageInfo ?? DiskImageInfo(format: .raw, fileSize: size)).unpackedSize(disk: diskSize)
            } else if let file {
                var info = imageInfo ?? DiskImageInfo(format: .raw)
                info.fileSize = info.fileSize ?? file.size
                unpacked = info.unpackedSize(disk: diskSize)
            }
        case .cloudImage where template.installer != nil:
            // An installer's ISO is kept as downloaded, and the staging bundle clones it from a cache on the library's
            // volume, or copies it unless an earlier attempt did. A cache on another volume than the startup library's
            // takes the download, which stops with that volume's name when it fills (ADR-0156).
            guard let image = catalog.first(where: { $0.id == template.image }) else { break }
            let cached = await images.isCached(image)
            let cacheIsHere = target == nil ? await store.isOnLibraryVolume(images.directory) : false
            if !cached, cacheIsHere || target != nil {
                let size = await downloadSize(of: image.url) ?? template.downloadSize
                download = size - min(size, await images.downloadedPart(of: image))
            }
            if !cacheIsHere, !fileIsStaged {
                mediaCopy = cached ? template.downloadSize : await downloadSize(of: image.url) ?? template.downloadSize
            }
        case .cloudImage:
            guard let image = catalog.first(where: { $0.id == template.image }) else { break }
            if await images.isCached(image) {
                copy = template.unpackedSize
            } else {
                let size = await downloadSize(of: image.url) ?? template.downloadSize
                let kept = await images.downloadedPart(of: image)
                download = size - min(size, kept)
                unpacked = template.unpackedSize
            }
        case .restoreImage where file == nil:
            var image = restoreImage
            if image == nil {
                image = try? await latestRestoreImage()
            }
            if let image {
                if await !images.isCached(image) {
                    let size = await downloadSize(of: image.url) ?? template.downloadSize
                    let kept = await images.downloadedPart(of: image)
                    download = size - min(size, kept)
                }
            } else {
                download = template.downloadSize
            }
        case .restoreImage, .installationMedia, .otherApp, .installerDisc:
            break
        }
        guard target != nil else {
            return CreationRoom(
                machine: StorageEstimate(
                    volumeName: volume.name, available: volume.available, download: download, mediaCopy: mediaCopy,
                    system: system + unpacked, diskSize: diskSize))
        }
        let machine = StorageEstimate(
            volumeName: volume.name, available: volume.available, download: 0, mediaCopy: mediaCopy,
            system: system + unpacked + copy, diskSize: diskSize)
        guard download + unpacked > 0, await store.isOnLibraryVolume(images.directory) else {
            return CreationRoom(machine: machine)
        }
        let cache = try await libraryVolume(on: nil)
        return CreationRoom(
            machine: machine,
            cache: StorageEstimate(
                volumeName: cache.name, available: cache.available, download: download, mediaCopy: 0,
                system: unpacked, diskSize: 0))
    }

    // Before a resumed creation goes on, from its record: a file it was handed is staged, or is handed again and
    // checked as it is received, an installer's ISO is copied again only when it is not staged, and a macOS download
    // goes on with the image it began.
    public func checkSpace(for creation: MachineCreation) async throws {
        // Its system is on its disk already.
        guard creation.phase != .setUp else { return }
        if let survey = creation.importSurvey {
            return try await checkImportRoom(
                survey, otherDisks: creation.request.importOtherDisks != false, volume: creation.request.volume)
        }
        let staged = creation.installationFile.map { InstallationFileInfo(name: $0.name, size: $0.size) }
        try await checkSpace(
            template(named: creation.request.image), diskSize: creation.request.diskSize, file: staged,
            restoreImage: creation.restoreImage, fileIsStaged: staged != nil || creation.mediaStaged,
            imageURL: creation.request.imageURL, checksum: creation.request.checksum, digest: creation.imageDigest,
            volume: creation.request.volume)
    }

    private func checkSpace(
        _ template: MachineTemplate, diskSize: UInt64, file: InstallationFileInfo?, restoreImage: RestoreImage? = nil,
        fileIsStaged: Bool = false, imageURL: URL? = nil, checksum: ImageChecksum? = nil, digest: FileDigest? = nil,
        imageInfo: DiskImageInfo? = nil, cached: Bool = false, volume: String? = nil
    ) async throws {
        func measure() async throws -> CreationRoom {
            try await self.estimate(
                template, diskSize: diskSize, file: file, restoreImage: restoreImage, fileIsStaged: fileIsStaged,
                imageURL: imageURL, checksum: checksum, digest: digest, imageInfo: imageInfo, cached: cached,
                volume: volume)
        }
        var room = try await measure()
        if room.shortfall != nil, await store.settleDeletes(within: Self.deleteWait) {
            room = try await measure()
        }
        if let short = room.shortfall {
            throw ServiceError.insufficientSpace(
                needed: short.needed, available: short.available, volume: short.volumeName, purpose: .creation)
        }
    }

    // A check that comes up short right after a delete waits this long for the space to come back (ADR-0053).
    static let deleteWait = Duration.seconds(120)

    // Before a library machine starts, is cloned or has a snapshot taken, on either engine: the room a
    // Virtualization.framework machine continues at, free now, so that it does not pause at once and so that the
    // writes a clone or a snapshot makes take new room (ADR-0073). A snapshot with memory, `.memory`, also needs the
    // room to save it (ADR-0064). A check that comes up short waits for the trash first, as a creation's does.
    // A growth also needs `needing` of the space for important use, as a creation needs its whole disk (ADR-0088).
    public func checkRoom(_ purpose: SpacePurpose, for machine: MachineConfiguration, needing: UInt64 = 0)
        async throws
    {
        var volume = try await libraryVolume(of: machine)
        let toRun = roomToRun()
        if Self.shortfall(of: volume, for: purpose, memorySize: machine.memorySize, needing: needing, toRun: toRun)
            != nil, await store.settleDeletes(within: Self.deleteWait)
        {
            volume = try await libraryVolume(of: machine)
        }
        if let refusal = Self.shortfall(
            of: volume, for: purpose, memorySize: machine.memorySize, needing: needing, toRun: toRun)
        {
            throw refusal
        }
    }

    private static func shortfall(
        of volume: LibraryVolume, for purpose: SpacePurpose, memorySize: UInt64, needing: UInt64, toRun: UInt64
    ) -> ServiceError? {
        if volume.free < toRun {
            return .insufficientSpace(
                needed: toRun, available: volume.free, volume: volume.name,
                purpose: purpose == .memory ? .snapshot : purpose)
        }
        let memory = SavedStateFiles.spaceNeeded(forMemory: memorySize)
        if purpose == .memory, volume.available < memory {
            return .insufficientSpace(
                needed: memory, available: volume.available, volume: volume.name, purpose: .memory)
        }
        if volume.available < needing {
            return .insufficientSpace(
                needed: needing, available: volume.available, volume: volume.name, purpose: purpose)
        }
        return nil
    }

    private func downloadSize(of url: URL) async -> UInt64? {
        if let known = downloadSizes[url] { return known }
        let size = await images.downloadSize(of: url)
        downloadSizes[url] = size
        return size
    }

    private func password(ofCreation id: VirtualMachineID) throws -> String? {
        try mapStorageErrors { try secrets.secret(for: id.description) }
    }

    private func newMachine(for creation: MachineCreation, template: MachineTemplate) throws -> MachineConfiguration {
        let request = creation.request
        let user = request.user ?? defaultUser
        var machine = MachineConfiguration(
            id: creation.id,
            name: request.name,
            operatingSystem: template.system,
            cpuCount: request.cpuCount,
            memorySize: request.memorySize,
            diskSize: request.diskSize,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: request.display ?? template.display,
            account: GuestAccount(
                user: user, authorizedKeys: request.authorizedKeys, enablesRemoteLogin: request.enablesRemoteLogin),
            engine: template.engine,
            clipboard: request.clipboard ?? .standard(for: template.system),
            creator: request.creator,
            lastBuild: appBuild,
            egress: request.egress.flatMap { $0 == .open ? nil : $0 }
        )
        if template.sound {
            machine.sound = Self.newSound(muted: request.creator != nil)
        }
        if let shares = request.shares, !shares.isEmpty {
            try checkShares(shares)
            machine.shares = shares
        }
        // A request that asks for it where it can't be is refused by the check below.
        if request.acceleratedGraphics ?? (template.acceleratedGraphics && machine.takesAcceleratedGraphics) {
            machine.acceleratedGraphics = true
        }
        do {
            try machine.validate()
            try GuestUserName.validate(user)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        return machine
    }

    // A machine's sound, with the microphone off whoever makes it (ADR-0099, ADR-0144).
    private static func newSound(muted: Bool) -> SoundSettings {
        SoundSettings(muted: muted, microphone: false)
    }

    // A name belongs to a machine, to a creation, or to one being checked or cloned.
    // An offline machine keeps its name, so that it finds it free when its volume is back (ADR-0159).
    private func reserve(_ name: String) async throws {
        guard !reservedNames.contains(name), try await !machines().contains(where: { $0.name == name }),
            await !store.offlineMachines().contains(where: { $0.configuration.name == name })
        else {
            throw ServiceError.machineExists(name)
        }
        guard try await !creations().contains(where: { $0.name == name }) else {
            throw ServiceError.creationExists(name, interrupted: true)
        }
        reservedNames.insert(name)
    }

    // MARK: - Imports (ADR-0117)

    // What the import child reads of another app's machine, before anything is recorded.
    public func surveyImport(_ source: HandedSource) async throws -> ImportSurvey {
        try refuseLibrarySource(source)
        try await gate.allowLaunch()
        return try await importing { try await importer.survey(source) }
    }

    // The OSMATES disc, into a file the client opened for writing: osmatesd never opens the person's path.
    public func writePreparationDisc(into file: FileHandle) async throws {
        try await gate.allowLaunch()
        try await storing { try await store.writeAgentDisc(into: file) }
    }

    // A file of a library machine or a staging bundle is cloned with `vm clone`, which has its own permission.
    private func refuseLibrarySource(_ source: HandedSource) throws {
        if source.files.contains(where: store.isInLibrary) {
            throw ServiceError.importRefused(.librarySource)
        }
    }

    // Read, identified and checked for room before anything is recorded, under the template of the system the survey
    // found. A Windows machine's identifier is the system UUID Windows saw, or the person's, or a new one; a Linux or
    // macOS machine's is new, as its identity is its MAC address or its machine identifier (ADR-0147 points 2 and 5). A
    // Keychain item a delete left under it goes first.
    private func beginImport(_ request: MachineRequest, source: HandedSource?) async throws -> MachineCreation {
        guard let source else {
            throw ServiceError.machineRequestRefused(MachineRequestProblem(.installationFile, .machineRequired))
        }
        try refuseLibrarySource(source)
        try await gate.allowLaunch()
        let survey = try await importing { try await importer.survey(source) }
        guard let template = MachineTemplate.imported(for: survey.system) else {
            throw ServiceError.importRefused(.malformed(.survey))
        }
        var request = request
        request.image = template.id
        request.installationFileName = source.name
        request.volume = try await resolvedVolume(of: request)
        if request.name.isEmpty {
            let taken = try await Set(machines().map(\.name) + creations().map(\.name)).union(reservedNames)
            request.name = MachineImportName.unique(survey.suggestedName, taken: taken)
        }
        let limits = ResourceLimits(of: template, host: host)
        if request.cpuCount == 0 {
            request.cpuCount = Self.clamp(survey.cpuCount ?? template.defaults.cpuCount, to: limits.cpuCounts)
        }
        if request.memorySize == 0 {
            let memory =
                (survey.memorySize ?? template.defaults.memorySize) / ResourceLimits.mebibyte
                * ResourceLimits.mebibyte
            request.memorySize = Self.clamp(memory, to: limits.memorySizes)
        }
        request.diskSize = Self.diskSize(of: survey)
        try validate(request)
        let id = try Self.importedIdentifier(request.importIdentity ?? .keep, survey: survey)
        // One PC per library: only Windows' identifier is its identity (ADR-0147 point 5).
        if survey.system == .windows {
            // Reserved before the library is read, so that another import of the machine sees it at once.
            if let other = reservedIdentifiers[id] {
                throw ServiceError.importRefused(.identityInUse(machine: other))
            }
            reservedIdentifiers[id] = request.name
        }
        defer { reservedIdentifiers[id] = nil }
        if survey.system == .windows {
            try await refuseIdentityInUse(id)
        }
        try await reserve(request.name)
        defer { reservedNames.remove(request.name) }
        try await checkImportRoom(survey, otherDisks: request.importOtherDisks != false, volume: request.volume)
        let creation = MachineCreation(
            id: id, request: request, phase: .copy,
            installationFile: InstallationFileRecord(name: source.name, size: survey.disk.estimate),
            importSurvey: survey)
        try await storing {
            try await stagingBundle { outOfBackups in
                try await store.beginCreation(creation, outOfBackups: outOfBackups)
            }
        }
        do {
            try? secrets.removeSecret(for: id.description)
            if let password = request.password, !password.isEmpty {
                try secrets.store(password, for: id.description)
            }
        } catch {
            await store.discardStaged(id)
            throw ServiceError.storageFailed(String(describing: error))
        }
        return creation
    }

    private static func clamp<Value: Comparable>(_ value: Value, to range: ClosedRange<Value>) -> Value {
        min(max(value, range.lowerBound), range.upperBound)
    }

    // An ASIF disk's size is known once it is converted (ADR-0147 point 1).
    private static func diskSize(of survey: ImportSurvey) -> UInt64 {
        max(survey.disk.virtualSize ?? 0, MachineConfiguration.minimumDiskSize)
    }

    private static func importedIdentifier(_ identity: ImportIdentity, survey: ImportSurvey) throws
        -> VirtualMachineID
    {
        guard survey.system == .windows else {
            if case .systemUUID = identity {
                throw ServiceError.machineRequestRefused(MachineRequestProblem(.identity, .identityNotForSystem))
            }
            return VirtualMachineID()
        }
        switch identity {
        case .keep:
            guard let found = survey.systemUUID else { throw ServiceError.importRefused(.systemUUIDUnknown) }
            return VirtualMachineID(found)
        case .systemUUID(let pasted):
            guard pasted.isUsableSystemUUID else {
                throw ServiceError.machineRequestRefused(MachineRequestProblem(.identity, .systemUUIDNotUsable))
            }
            return VirtualMachineID(pasted)
        case .new:
            return VirtualMachineID()
        }
    }

    // One PC per library: a UUID a machine, a staging bundle or a creation has is refused.
    private func refuseIdentityInUse(_ id: VirtualMachineID) async throws {
        if let machine = try await machines().first(where: { $0.id == id }) {
            throw ServiceError.importRefused(.identityInUse(machine: machine.name))
        }
        if let creation = try await creations().first(where: { $0.id == id }) {
            throw ServiceError.importRefused(.identityInUse(machine: creation.name))
        }
    }

    // Sources of sparse extents take what their grains and clusters hold, and an ASIF disk its file twice, which is
    // refused up front when it does not fit; one with flat, plain or RAW data skips its zeros and the copy's own bound
    // decides (ADR-0104, ADR-0147 point 7).
    private func checkImportRoom(_ survey: ImportSurvey, otherDisks: Bool, volume target: String?) async throws {
        let disks = otherDisks ? survey.disks : [survey.disk]
        let needed = disks.filter(\.sparseOnly).map(\.room).saturatingSum
        guard needed > 0 else { return }
        var volume = try await libraryVolume(on: target)
        if needed > volume.available, await store.settleDeletes(within: Self.deleteWait) {
            volume = try await libraryVolume(on: target)
        }
        guard needed <= volume.available else {
            throw ServiceError.insufficientSpace(
                needed: needed, available: volume.available, volume: volume.name, purpose: .creation)
        }
    }

    // The machine in its staging bundle: for Windows the firmware, its variables naming Windows Boot Manager, a new TPM
    // and the Mac's local time; for Windows and Linux the OSMATES disc. Then its disks' current state from the handed
    // files, and a macOS machine's platform files; it joins the library once the files read the same at the end, with
    // what the conversion found of an ASIF disk (ADR-0117, ADR-0147).
    public func finishImport(
        _ creation: MachineCreation, source: HandedSource?, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        let template = try template(named: creation.request.image)
        guard let recorded = creation.importSurvey, recorded.system == template.system else {
            throw ServiceError.invalidSpecification("\(creation.name) has no import recorded.")
        }
        guard let source else {
            throw ServiceError.installationFileNeeded(
                file: creation.installationFile?.name ?? creation.name, creation: creation.name, kind: .machine)
        }
        try refuseLibrarySource(source)
        var windows: WindowsImportFirmware?
        if case .windows(let boot)? = recorded.boot {
            let firmware = try await fetching { try await images.firmware(.edk2SecureBoot) }
            let zone = TimeZone(identifier: await hostLocale.current().timeZone) ?? .current
            let clock =
                RealTimeClockOffset(zoneOffset: zone.secondsFromGMT(for: .now)) ?? RealTimeClockOffset(seconds: 0)
            windows = WindowsImportFirmware(firmware: firmware, boot: boot, clock: clock)
        }
        let network = try await importedNetwork(for: creation.request, survey: recorded)
        var machine = try newImport(for: creation, template: template, survey: recorded, network: network)
        if let windows {
            machine.firmware = try await firmwareRecord(of: windows.firmware)
        }
        try await gate.allowLaunch()
        let bundle = try await storing { try await store.stageImport(machine, windows: windows) }
        let volume = try await libraryVolume(on: creation.request.volume)
        let limit = volume.available - min(volume.available, roomToRun())
        let otherDisks = creation.request.importOtherDisks != false
        let options = ImportConversion(
            otherDisks: otherDisks, macIdentifier: creation.request.importIdentity != .new)
        // The child surveys the files again before it writes the disk's first bytes.
        progress(.readingMachine)
        let total = (otherDisks ? recorded.disks : [recorded.disk]).map(\.estimate).saturatingSum
        let converted = try await resumable(creation, file: .machine) {
            try await importing(onto: creation.request.volume) {
                try await importer.convert(source, into: bundle.url, limit: limit, options: options) { written in
                    if written > 0 {
                        progress(.convertingDisk(written: min(written, total), total: total))
                    }
                }
            }
        }
        guard converted.disk.file == recorded.disk.file else {
            throw ServiceError.importRefused(.changedWhileRead(file: recorded.disk.file))
        }
        guard Self.isSameMachine(converted, as: recorded, otherDisks: otherDisks) else {
            throw ServiceError.importRefused(.otherMachine)
        }
        // An ASIF disk's size, and the other disks' sizes, are the conversion's.
        let joined = try newImport(for: creation, template: template, survey: converted, network: network)
        if joined != machine {
            try await storing { try await store.updateStaged(joined) }
        }
        progress(.finishing)
        try await storing { try await store.commitStaged(joined.id) }
        await joinedLibrary(joined)
        return joined
    }

    // A resume takes whatever files are handed, so they must read as the machine surveyed when the import began: its
    // system, its disks, its boot partition, and, when its settings gave them, its system UUID and its Mac platform
    // files. A renamed folder still is. An ASIF disk recorded before its conversion is compared by its file's size,
    // which the conversion lowered to the disk's when the file was larger.
    private static func isSameMachine(_ converted: ImportSurvey, as recorded: ImportSurvey, otherDisks: Bool) -> Bool {
        func same(_ one: ImportedDisk, _ other: ImportedDisk) -> Bool {
            guard one.format == other.format else { return false }
            guard let recordedSize = other.virtualSize else {
                return one.estimate == min(other.estimate, one.virtualSize ?? .max)
            }
            return one.virtualSize == recordedSize
        }
        guard converted.system == recorded.system, same(converted.disk, recorded.disk),
            !otherDisks
                || converted.otherDisks.count == recorded.otherDisks.count
                    && zip(converted.otherDisks, recorded.otherDisks).allSatisfy({ same($0, $1) }),
            recorded.systemUUID == nil || converted.systemUUID == recorded.systemUUID,
            converted.platformDigest == recorded.platformDigest
        else { return false }
        switch (converted.boot, recorded.boot) {
        case (.windows(let now)?, .windows(let then)?):
            return now.partition == then.partition && now.firstLBA == then.firstLBA && now.sectors == then.sectors
                && now.partitionGUID == then.partitionGUID
        case (let now?, let then?):
            return now == then
        case (_?, nil):
            return true
        case (nil, _):
            return false
        }
    }

    // Linux keeps its settings' MAC address unless a library machine has it or the person asked for a new identity
    // (ADR-0147 point 2); others get a new one, as ADR-0117 point 10 says.
    private func importedNetwork(for request: MachineRequest, survey: ImportSurvey) async throws -> NetworkAttachment {
        guard survey.system == .linux, request.importIdentity != .new, let found = survey.macAddress else {
            return .nat(macAddress: MACAddress.randomLocallyAdministered())
        }
        let inUse = try await machines().contains { $0.network?.macAddress == found }
        return .nat(macAddress: inUse ? MACAddress.randomLocallyAdministered() : found)
    }

    // A Windows machine's account comes from the agent's first signed-in user; a Linux or macOS machine's from the
    // request, else the same way. What the guest sees beside its identity is OSMates'.
    private func newImport(
        for creation: MachineCreation, template: MachineTemplate, survey: ImportSurvey, network: NetworkAttachment
    ) throws -> MachineConfiguration {
        let request = creation.request
        let system = template.system
        let identity: ImportRecord.Identity =
            switch system {
            case .linux, .freeBSD: network.macAddress == survey.macAddress ? .kept : .new
            case .windows, .macOS: request.importIdentity == .new ? .new : .kept
            }
        let otherDisks = request.importOtherDisks != false ? survey.otherDisks : []
        var leftBehind = survey.leftBehind
        if !survey.otherDisks.isEmpty, otherDisks.isEmpty {
            let names = survey.otherDisks.map(\.file)
            if let index = leftBehind.firstIndex(where: { if case .otherDisks = $0 { true } else { false } }),
                case .otherDisks(let unread) = leftBehind[index]
            {
                leftBehind[index] = .otherDisks(names + unread)
            } else {
                leftBehind.append(.otherDisks(names))
            }
        }
        var record = ImportRecord(survey, identity: identity)
        record.leftBehind = leftBehind
        // An ASIF disk's size comes with its conversion, and the list with it: staged before, the machine lists none.
        let dataDisks =
            otherDisks.allSatisfy({ $0.virtualSize != nil })
            ? otherDisks.enumerated().compactMap { index, disk in
                disk.virtualSize.map {
                    DataDisk(file: MachineBundle.dataDiskName(index + 2), size: $0, from: disk.file)
                }
            } : []
        var machine = MachineConfiguration(
            id: creation.id, name: request.name, operatingSystem: system, cpuCount: request.cpuCount,
            memorySize: request.memorySize, diskSize: Self.diskSize(of: survey), network: network,
            display: request.display ?? template.display,
            account: GuestAccount(user: system == .windows ? "" : request.user ?? ""),
            clipboard: request.clipboard ?? .standard(for: system), creator: request.creator, lastBuild: appBuild,
            imported: record, dataDisks: dataDisks.isEmpty ? nil : dataDisks,
            diskBus: system == .linux ? survey.disk.controller?.bus : nil,
            egress: request.egress.flatMap { $0 == .open ? nil : $0 })
        if machine.takesSound {
            machine.sound = Self.newSound(muted: request.creator != nil)
        }
        do {
            try machine.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        return machine
    }

    private func importing<Result: Sendable>(
        onto volume: String? = nil, _ operation: () async throws -> Result
    ) async throws -> Result {
        do {
            return try await operation()
        } catch let problem as ImportProblem {
            throw ServiceError.importRefused(problem)
        } catch let exceeded as ImportRoomExceeded {
            let volume = try await libraryVolume(on: volume)
            throw ServiceError.insufficientSpace(
                needed: exceeded.needed, available: exceeded.available, volume: volume.name, purpose: .creation)
        } catch {
            return try await examining { throw error }
        }
    }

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
    // person's user-data the machine keeps.
    public func refreshSeed(of machine: MachineConfiguration) async throws {
        // Imported or installed by hand, it has none: a new instance would change the person's system (ADR-0204).
        guard machine.operatingSystem == .linux, !machine.takesAgentFromDisc else { return }
        let userData = try await storing { try await store.userData(of: machine.id) }
        guard let seed = seed(for: machine, userData: userData) else { return }
        try await storing { try await store.writeSeed(seed, for: machine.id) }
    }

    // The desktop is the one of the template the machine's image names, so a seed written again keeps it (ADR-0136).
    // Only a template's creation seals, so a seed written again never does (ADR-0162). A clone is a new instance, whose
    // cloud-init would set the locale again over what its guest has now, so only the machine made has it (ADR-0165).
    private func seed(for machine: MachineConfiguration, userData: GuestUserData?, sealing: Bool = false)
        -> CloudInitSeed?
    {
        guard machine.operatingSystem == .linux, let macAddress = machine.network?.macAddress else { return nil }
        let template = machine.source.flatMap { MachineTemplate.named($0.image, in: templates) }
        // The instance stays the same, so cloud-init does not set the machine up again.
        return CloudInitSeed(
            instanceID: machine.id.description.lowercased(),
            hostname: machine.name,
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
            console: LinuxCreationPlan(engine: machine.engine).console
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
    private func freeBSDSeed(for machine: MachineConfiguration) -> NuageinitSeed? {
        guard machine.operatingSystem == .freeBSD, machine.network != nil else { return nil }
        return NuageinitSeed(
            instanceID: machine.id.description.lowercased(), hostname: machine.name, user: machine.account.user,
            authorizedKeys: machine.account.authorizedKeys, nameservers: hostNetwork.nameservers())
    }

    // The first answer of a library machine's guest agent; true when this one was it (ADR-0090).
    public func recordFirstAgentAnswer(of id: VirtualMachineID, at date: Date = .now) async throws -> Bool {
        guard var current = try await machines().first(where: { $0.id == id }), current.firstAgentAnswer == nil else {
            return false
        }
        current.firstAgentAnswer = date
        try await storing { [current] in try await store.update(current) }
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

    // The guest took the host name its clone was left to take (ADR-0156).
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
    private func recordsBuild(in machine: inout MachineConfiguration) -> Bool {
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
        isEphemeral: Bool,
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
        // Only the grants made for clones too, whoever clones, with their placeholders and ends (ADR-0160).
        let grants = preset?.keepsCredentialGrants == false ? [] : source.grants.filter(\.includesClones)
        clone.credentials = grants.isEmpty ? nil : grants
        // A clone is a new PC, without the import's disc (ADR-0117); a Linux one gets a seed, whose account needs a
        // name (ADR-0147 point 2). Its origin makes a clone of Linux installed by hand a plain machine too (ADR-0204).
        if source.takesAgentFromDisc, source.operatingSystem == .linux, clone.account.user.isEmpty {
            clone.account.user = defaultUser
        }
        clone.imported = nil
        clone.id = VirtualMachineID()
        clone.name = name
        // A guest without cloud-init keeps its source's host name until its agent sets the clone's (ADR-0156).
        let installer = source.source.flatMap { MachineTemplate.named($0.image, in: templates) }?.installer
        clone.guestHostName = installer == nil ? nil : name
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
        if !keepsDisc || creator != nil {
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
        try await reserve(name)
        defer { reservedNames.remove(name) }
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

    // The name stays the pull's until it is released, so that no machine takes it while the image comes.
    public func reserveName(_ name: String) async throws {
        try await reserve(name)
    }

    public func releaseName(_ name: String) {
        reservedNames.remove(name)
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
    private func joinedLibrary(_ machine: MachineConfiguration) async {
        _ = try? await sshKey(of: machine)
        _ = try? await writeSSHConfiguration()
    }

    public func sshKey(of machine: MachineConfiguration) async throws -> SSHPublicKey {
        try await storing { try await store.sshKey(for: machine.id, name: machine.name) }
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

    // MARK: - Snapshots (ADR-0013, ADR-0079)

    public func snapshots(of machine: MachineConfiguration) async throws -> [SnapshotRecord] {
        try await storing { try await store.snapshots(of: machine.id) }
    }

    public func snapshotDetails(of machine: MachineConfiguration, includingReclaimableBytes: Bool) async throws
        -> [SnapshotDetails]
    {
        var details: [SnapshotDetails] = []
        for record in try await snapshots(of: machine) {
            details.append(
                await store.details(
                    of: record, of: machine.id, includingReclaimableBytes: includingReclaimableBytes))
        }
        return details
    }

    // By identifier, or by a name only one snapshot has.
    public func snapshot(named name: String, of machine: MachineConfiguration) async throws -> SnapshotRecord {
        do {
            return try await snapshots(of: machine).find(name)
        } catch SnapshotError.ambiguousName(let name, let ids) {
            throw ServiceError.ambiguousSnapshot(name, ids)
        } catch SnapshotError.noSuchSnapshot(let name) {
            throw ServiceError.noSuchSnapshot(name)
        }
    }

    // Among the snapshots programs in the guest took only, by identifier or by a name only one of them has (ADR-0131).
    public func guestSnapshot(named name: String, of machine: MachineConfiguration) async throws -> SnapshotRecord {
        do {
            return try await snapshots(of: machine).takenByGuest.find(name)
        } catch SnapshotError.ambiguousName(let name, let ids) {
            throw ServiceError.invalidInput(GuestHostWords.ambiguous(name, ids: ids))
        } catch SnapshotError.noSuchSnapshot(let name) {
            throw ServiceError.invalidInput(GuestHostWords.noGuestSnapshot(name, of: machine.name))
        }
    }

    // A name programs in the guest give is checked against their own snapshots: the person's names stay theirs.
    public func checkFreeGuestName(_ name: String, of machine: MachineConfiguration) async throws {
        do {
            try SnapshotRecord.validate(name: name)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        if try await snapshots(of: machine).takenByGuest.contains(where: { $0.name == name }) {
            throw ServiceError.invalidInput(GuestHostWords.nameInUse(name, of: machine.name))
        }
    }

    // What the volume keeps beside the machine's disk as it is now, and its memory file, for a snapshot programs in the
    // guest or an agent ask for (ADR-0131, ADR-0079).
    public func snapshotRoom(for machine: MachineConfiguration, memory: Bool) async throws -> SnapshotRoom {
        let volume = try await libraryVolume(of: machine)
        let allocated = await store.diskUsage(of: machine.id)?.allocated ?? 0
        return SnapshotRoom(
            free: volume.free, floor: roomToRun(), allocated: allocated,
            memory: memory ? SavedStateFiles.spaceNeeded(forMemory: machine.memorySize) : nil)
    }

    public func changeGuestNotice(of id: VirtualMachineID, _ change: @Sendable (GuestNotice) -> GuestNotice)
        async throws
        -> GuestNotice
    {
        guard var machine = try await machines().first(where: { $0.id == id }) else {
            throw ServiceError.unknownMachine(id)
        }
        let notice = change(machine.guestNotice ?? GuestNotice())
        machine.guestNotice = notice
        try await storing { [machine] in try await store.update(machine) }
        return notice
    }

    // Take Snapshot and Rename give a name no other snapshot of the machine has.
    public func checkFreeName(_ name: String, of machine: MachineConfiguration, besides id: UUID? = nil) async throws {
        do {
            try SnapshotRecord.validate(name: name)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        if try await snapshots(of: machine).contains(where: { $0.name == name && $0.id != id }) {
            throw ServiceError.snapshotNameInUse(name)
        }
    }

    public func newSnapshot(
        named name: String?, origin: SnapshotOrigin = .manual, hardware: MachineHardware, includingMemory: Bool,
        partitionGrowth: PartitionGrowth? = nil, windowsDrivers: WindowsDriverRecord? = nil
    ) throws -> SnapshotRecord {
        let now = Date.now
        let record = SnapshotRecord(
            name: name ?? origin.automaticName ?? now.formatted(.iso8601), createdAt: now,
            includesMemory: includingMemory, hostBuild: includingMemory ? hostBuild : nil, origin: origin,
            hardware: hardware, partitionGrowth: partitionGrowth, windowsDrivers: windowsDrivers)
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
        store.bundle(for: machine.id).snapshot(snapshot.id).savedState.url
    }

    public func stageSnapshot(
        _ snapshot: SnapshotRecord, of machine: MachineConfiguration, withSuspendedMemory: Bool = false
    ) async throws {
        try await storing {
            try await store.stageSnapshot(snapshot.id, of: machine.id, withSuspendedMemory: withSuspendedMemory)
        }
    }

    public func commitSnapshot(_ snapshot: SnapshotRecord, screen: Data? = nil, of machine: MachineConfiguration)
        async throws
    {
        try await storing { try await store.commitSnapshot(snapshot, screen: screen, of: machine.id) }
    }

    public func updateSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async throws {
        try await storing { try await store.updateSnapshot(snapshot, of: machine.id) }
    }

    public func snapshotScreen(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async throws -> Data? {
        try await storing { try await store.snapshotScreen(snapshot.id, of: machine.id) }
    }

    public func discardStagedSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async {
        await store.discardStagedSnapshot(snapshot.id, of: machine.id)
    }

    public func deleteSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async throws {
        guard !revertTargets.contains(snapshot.id) else { throw ServiceError.machineBeingReverted(machine.name) }
        try await storing { try await store.deleteSnapshot(snapshot.id, of: machine.id) }
    }

    // Until `endRevert`, so that no retention or deletion takes the snapshot from under the revert.
    public func beginRevert(to snapshot: SnapshotRecord) {
        revertTargets.insert(snapshot.id)
    }

    public func endRevert(to snapshot: SnapshotRecord) {
        revertTargets.remove(snapshot.id)
    }

    // After an automatic snapshot or a lower keep: the oldest of each of `kinds` beyond the policy's keep, leaving the
    // revert targets and a macOS machine's way back alone. Returns those deleted, and why it stopped if a deletion failed, which leaves the snapshot
    // that caused it in place (ADR-0079).
    public func prune(_ machine: MachineConfiguration, kinds: [SnapshotOrigin.Kind]) async
        -> (pruned: [SnapshotRecord], failure: String?)
    {
        let current = (try? await machines().first { $0.id == machine.id }) ?? machine
        let snapshots: [SnapshotRecord]
        do {
            snapshots = try await self.snapshots(of: current).filter { !revertTargets.contains($0.id) }
        } catch {
            return ([], String(describing: error))
        }
        var pruned: [SnapshotRecord] = []
        let spared = current.sparedSnapshots
        for snapshot in kinds.flatMap({ current.snapshotPolicy.prunable(snapshots, of: $0, sparing: spared) })
        where !revertTargets.contains(snapshot.id) {
            do {
                try await deleteSnapshot(snapshot, of: current)
            } catch {
                return (pruned, (error as? ServiceError)?.description ?? String(describing: error))
            }
            pruned.append(snapshot)
        }
        return (pruned, nil)
    }

    public static let keptSessionSnapshots = 3

    // The last 3 snapshots of agents' sessions stay, the latest of every session still live, and those the person keeps;
    // older ones go once a new one is taken (ADR-0077 point 10, ADR-0079).
    public func trimSessionSnapshots(of machine: MachineConfiguration) async {
        let sessions = ((try? await snapshots(of: machine)) ?? []).filter { $0.session != nil && !$0.isKept }
            .sorted { $0.createdAt < $1.createdAt }
        var kept = Set(sessions.suffix(Self.keptSessionSnapshots).map(\.id))
        for snapshot in sessions.reversed() {
            guard let mark = snapshot.session, mark.isLive else { continue }
            if !sessions.contains(where: { kept.contains($0.id) && $0.session?.session == mark.session }) {
                kept.insert(snapshot.id)
            }
        }
        for snapshot in sessions where !kept.contains(snapshot.id) {
            try? await deleteSnapshot(snapshot, of: machine)
        }
    }

    // Every revert gives a Windows machine a new VM generation, with memory or without: the guest runs again from a
    // state it ran from before. A memory snapshot puts back the processors, memory, display and processor model it was
    // saved with (ADR-0096), so that the memory meets its configuration; a disk snapshot keeps today's. The disk's
    // size follows the disk (ADR-0079), and so does a growth its guest had yet to make (ADR-0088). Returns the machine
    // as it is now.
    // The guest hears of every revert from the notice this write carries, with why its memory stays out when the
    // revert starts the disk instead (ADR-0131).
    public func revert(
        _ machine: MachineConfiguration, to snapshot: SnapshotRecord, by who: GuestNotice.Revert.Who = .person,
        bootedBecause reason: String? = nil
    ) async throws -> MachineConfiguration {
        // Read before the files go back, so that a reverted machine never keeps its generation.
        let volume =
            machine.engine == .hypervisor
            ? try await storing { try await store.volumeIdentifier(of: machine.id) } : nil
        let firmwareBack = await store.snapshotHoldsFirmware(snapshot.id, of: machine.id)
        try await storing { try await store.revert(machine.id, to: snapshot.id) }
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        let recorded = current
        // The disc goes back with the drive its memory holds (ADR-0152).
        if snapshot.includesMemory {
            current.hardware = snapshot.hardware
            current.disc = snapshot.disc
        }
        current.diskSize = snapshot.hardware.diskSize
        current.partitionGrowth = snapshot.partitionGrowth
        // The firmware.fd the snapshot held came back with its record; one without keeps the machine's (ADR-0172).
        if firmwareBack {
            current.firmware = snapshot.firmware
        }
        // The guest's drivers are the snapshot's; a revert that takes the app's set away keeps it from installing by
        // itself again (ADR-0114).
        let set = WindowsDriverSet.current.id
        if snapshot.windowsDrivers?.set == set {
            current.windowsDriversUndone = nil
        } else if recorded.windowsDrivers?.set == set {
            current.windowsDriversUndone = set
        }
        current.windowsDrivers = snapshot.windowsDrivers
        current.guestNotice = (current.guestNotice ?? GuestNotice()).reverted(
            GuestNotice.Revert(snapshot, at: .now, by: who, bootedBecause: reason))
        // The guest's macOS is the snapshot's, which its agent reports at the next connection (ADR-0133).
        current.macOS = nil
        // The snapshot keeps the state it goes back to, so its next start saves nothing (ADR-0094).
        let recordedBuild = recordsBuild(in: &current)
        if current != recorded || recordedBuild {
            try await storing { [current] in try await store.update(current) }
        }
        guard machine.engine == .hypervisor else { return current }
        return try await renewGeneration(of: current, onVolume: volume)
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
    private func stagingBundle<Result: Sendable>(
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

    private func mapStorageErrors<Result>(_ operation: () throws -> Result) throws -> Result {
        do {
            return try operation()
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

    // A copy or a download that filled the volume, which the creation resumes from once there is room (ADR-0104).
    private func resumable<Result: Sendable>(
        _ creation: MachineCreation, file: InstallationFileKind?, _ operation: () async throws -> Result
    ) async throws -> Result {
        do {
            return try await operation()
        } catch let filled as VolumeFilled {
            throw ServiceError.volumeFilled(
                volume: filled.volume, purpose: .creation, creation: creation.name, file: file)
        }
    }

    private func storing<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        try await mapping(operation, to: ServiceError.storageFailed)
    }

    // A handed file that cannot be read or copied.
    private func examining<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        try await mapping(operation, to: ServiceError.mediaUnreadable)
    }

    private func fetching<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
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
