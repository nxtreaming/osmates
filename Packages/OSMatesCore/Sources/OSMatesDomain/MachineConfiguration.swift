import Foundation

public struct MachineConfiguration: Codable, Hashable, Sendable, Identifiable, ConfiguredMachine {
    // Version 2 gave a machine a host name apart from its name (ADR-0235).
    public static let currentVersion = 2

    public var version: Int
    public var id: VirtualMachineID
    // What people call it, free text (ADR-0235).
    public var name: String
    // Its name in ssh, on the network and in a Linux guest, a DNS label (ADR-0235).
    public var hostName: String
    public var operatingSystem: GuestOperatingSystem
    public var cpuCount: Int
    public var memorySize: UInt64
    // The disk image's size, which every start takes from the image (ADR-0088).
    public var diskSize: UInt64
    public var network: NetworkAttachment?
    public var display: DisplaySpec?
    public var source: ImageSource?
    public var account: GuestAccount
    public var createdAt: Date
    // Absent for the system's standard engine; a machine never changes engine (ADR-0187).
    public var chosenEngine: VirtualMachineEngineKind?
    // Deleted once it stops (ADR-0033).
    public var isEphemeral: Bool
    public var owner: MachineOwner?
    // A throwaway run's clone, whose owner is the osmatesd that runs it: that owner's end is the run's end
    // (ADR-0124). Absent is an owner that asked for the clone.
    public var ownedByRun: Bool?
    public var origin: MachineOrigin?
    public var clipboard: ClipboardSharing
    // Absent is on; only off is written (ADR-0243).
    public var dragAndDrop: Bool?
    // A Windows machine's apps get launchers in Applications; absent is on, only off is written (ADR-0249 point 15).
    public var appLaunchers: Bool?
    // Folders of the Mac the guest sees (ADR-0043, ADR-0082).
    public var shares: [SharedFolder]
    // How Command reaches a Windows or Linux guest from its window; unset is Mac Style (ADR-0054).
    public var shortcuts: ShortcutProfile?
    // The VM Generation ID of a machine on the engine, renewed at a revert, a clone and on another volume (ADR-0064).
    public var generation: MachineGeneration?
    // An engine machine's, written when it is made and never at a start (ADR-0096).
    public var processor: ProcessorModel?
    // A Windows machine's EDK2 build in firmware.fd, written when it is made and when the person updates it; absent is
    // unknown (ADR-0172).
    public var firmware: FirmwareRecord?
    // The key of the agent's client that made it, by a creation or a clone; nil for the person's (ADR-0077 point 4).
    public var creator: String?
    // When osmatesd snapshots the machine by itself (ADR-0079).
    public var snapshotPolicy: SnapshotPolicy
    // A macOS machine's restore image's minimums; nil when none was recorded (ADR-0079).
    public var requirements: MachineRequirements?
    // Mac ports forwarded to the guest through its agent; nil is none (ADR-0084).
    public var forwards: [PortForward]?
    // The settings the clone was made with (ADR-0082).
    public var preset: MachinePreset?
    // A folder of the Mac copied into the guest, whose diff comes out (ADR-0082). A clone never takes it.
    public var workspace: WorkspaceRecord?
    // The size the guest's system volume is to fill at its next start, until it does (ADR-0088).
    public var partitionGrowth: PartitionGrowth?
    // When its guest agent first answered; a Linux machine without it is told how to install the agent (ADR-0090).
    public var firstAgentAnswer: Date?
    // A Linux server made with a password: its first seed carries the hash for the guest's first boot, and no start
    // writes it again until the guest agent's first answer; absent then, and on every other machine (ADR-0215).
    public var seedHoldsPassword: Bool?
    // Its guest agent answered in its last run; a macOS machine gets the tools share only at a cold boot after a run
    // without it, a nil one too (ADR-0093).
    public var agentAnsweredInLastRun: Bool?
    // The build of OSMates that made, last started or last reverted it (ADR-0094).
    public var lastBuild: AppBuild?
    // Whether agents' sessions on it are recorded; absent is off (ADR-0101).
    public var recording: RecordingSetting?
    // An engine or a macOS machine's, absent there muted with the microphone off; a Linux machine on
    // Virtualization.framework has the sound device only with it (ADR-0099, ADR-0144).
    public var sound: SoundSettings?
    // An engine machine's camera; absent is off (ADR-0198).
    public var camera: CameraSettings?
    // An engine machine's security key; absent is off, and a clone starts without it (ADR-0199).
    public var securityKey: Bool?
    // Its worker keeps the Mac from idle sleep while it runs; absent is off (ADR-0109).
    public var keepsMacAwake: Bool?
    // osmatesd starts it without a window when the person logs in to the Mac; absent is off (ADR-0123).
    public var startsAtLogin: Bool?
    // osmatesd restarts it when its guest agent stops answering for 3 minutes; absent is off (ADR-0158).
    public var watchdog: Bool?
    // The app's Windows driver set the guest got, and when, after which snapshot; nil is unknown (ADR-0114).
    public var windowsDrivers: WindowsDriverRecord?
    // The id of the app's set a revert took away, which then installs only when a start asks (ADR-0114).
    public var windowsDriversUndone: String?
    // Rosetta for Linux's share from its next cold start, for a Linux machine; absent is off (ADR-0134).
    public var rosetta: Bool?
    // Secure Boot from a Linux machine's next cold start: absent leaves its variable store as the firmware makes it,
    // true turns it on with Virtualization.framework's default keys, false off (ADR-0167).
    public var secureBoot: Bool?
    // 3D acceleration from its next start, for a Linux or Windows machine with a display; absent is the system's
    // default, off for Linux and on for Windows (ADR-0157, ADR-0193).
    public var acceleratedGraphics: Bool?
    // A Windows machine's displays from its next start, each a window of its own; absent is one (ADR-0188).
    public var displayCount: Int?
    // The guest runs its own hypervisor from its next start, on a Mac that offers it; absent is off (ADR-0205).
    public var nestedVirtualization: Bool?
    // HDR from its next start, for a machine whose GPU gives an EDID; absent is off (ADR-0206).
    public var highDynamicRange: Bool?
    // A Linux guest's 3D driver took no BLOB_ALIGNMENT, so it places the GPU's memory on its own 4 KiB pages, and the
    // engine maps the guest's addresses in pages of that size from its next start. Absent is the Mac's 16 KiB; a
    // driver that takes it again clears it (ADR-0193 point 7).
    public var fourKiBPages: Bool?
    // The latest revert and the latest restart programs in the guest asked for, which the guest agent hears of;
    // absent is none (ADR-0131).
    public var guestNotice: GuestNotice?
    // A machine another app made, which a clone does not take (ADR-0117, ADR-0147).
    public var imported: ImportRecord?
    // Disks after the root one, disk-2.img and on, which an import brought; nil is none (ADR-0147 point 7).
    public var dataDisks: [DataDisk]?
    // The bus of a Linux machine's disks on Virtualization.framework; nil is virtio (ADR-0147 point 2).
    public var diskBus: DiskBus?
    // What the machine may reach; nil is open (ADR-0086).
    public var egress: EgressPolicy?
    // The disc in drive 1, by the path the person chose, for every start until it is ejected; absent when empty
    // (ADR-0152).
    public var disc: URL?
    // The host name a Linux guest takes from its agent at its next start, after a clone or a change; absent once it
    // has (ADR-0156, ADR-0235).
    public var guestHostName: String?
    // The credentials granted to it, one grant each; nil is none (ADR-0160).
    public var credentials: [CredentialGrant]?
    // When it became a template: it never starts or changes, and new machines are clones of it; absent is a machine
    // (ADR-0161).
    public var templateSince: Date?
    // A library macOS machine's system as its agent last reported it and what Software Update last offered it; a
    // revert forgets it and a snapshot's clone has none (ADR-0133).
    public var macOS: MacOSRecord?
    // The registry's image a pulled template came from (ADR-0186).
    public var pulledFrom: PulledImage?
    // The USB devices it attaches again whenever they are given to OSMates while it runs; nil is none (ADR-0191).
    public var usbDevices: [USBDeviceKey]?

    public init(
        id: VirtualMachineID = VirtualMachineID(),
        name: String,
        hostName: String? = nil,
        operatingSystem: GuestOperatingSystem = .linux,
        cpuCount: Int,
        memorySize: UInt64,
        diskSize: UInt64,
        network: NetworkAttachment?,
        display: DisplaySpec? = nil,
        source: ImageSource? = nil,
        account: GuestAccount,
        createdAt: Date = .now,
        engine: VirtualMachineEngineKind? = nil,
        isEphemeral: Bool = false,
        owner: MachineOwner? = nil,
        ownedByRun: Bool? = nil,
        origin: MachineOrigin? = nil,
        clipboard: ClipboardSharing = .off,
        dragAndDrop: Bool? = nil,
        appLaunchers: Bool? = nil,
        shares: [SharedFolder] = [],
        shortcuts: ShortcutProfile? = nil,
        generation: MachineGeneration? = nil,
        processor: ProcessorModel? = nil,
        snapshotPolicy: SnapshotPolicy = .standard,
        requirements: MachineRequirements? = nil,
        creator: String? = nil,
        forwards: [PortForward]? = nil,
        preset: MachinePreset? = nil,
        workspace: WorkspaceRecord? = nil,
        partitionGrowth: PartitionGrowth? = nil,
        firstAgentAnswer: Date? = nil,
        agentAnsweredInLastRun: Bool? = nil,
        lastBuild: AppBuild? = nil,
        recording: RecordingSetting? = nil,
        sound: SoundSettings? = nil,
        camera: CameraSettings? = nil,
        securityKey: Bool? = nil,
        keepsMacAwake: Bool? = nil,
        startsAtLogin: Bool? = nil,
        watchdog: Bool? = nil,
        windowsDrivers: WindowsDriverRecord? = nil,
        windowsDriversUndone: String? = nil,
        rosetta: Bool? = nil,
        secureBoot: Bool? = nil,
        acceleratedGraphics: Bool? = nil,
        displayCount: Int? = nil,
        nestedVirtualization: Bool? = nil,
        highDynamicRange: Bool? = nil,
        fourKiBPages: Bool? = nil,
        guestNotice: GuestNotice? = nil,
        imported: ImportRecord? = nil,
        dataDisks: [DataDisk]? = nil,
        diskBus: DiskBus? = nil,
        egress: EgressPolicy? = nil,
        disc: URL? = nil,
        guestHostName: String? = nil,
        credentials: [CredentialGrant]? = nil,
        templateSince: Date? = nil,
        usbDevices: [USBDeviceKey]? = nil
    ) {
        version = Self.currentVersion
        self.id = id
        self.name = name
        self.hostName = hostName ?? HostName.base(from: name, system: operatingSystem)
        self.operatingSystem = operatingSystem
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskSize = diskSize
        self.network = network
        self.display = display
        self.source = source
        self.account = account
        // config.json keeps whole seconds.
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        chosenEngine = engine == .standard(for: operatingSystem) ? nil : engine
        self.isEphemeral = isEphemeral
        self.owner = owner
        self.ownedByRun = ownedByRun
        self.origin = origin
        self.clipboard = clipboard
        self.dragAndDrop = dragAndDrop
        self.appLaunchers = appLaunchers
        self.shares = shares
        self.shortcuts = shortcuts
        self.generation = generation
        self.snapshotPolicy = snapshotPolicy
        self.requirements = requirements
        self.creator = creator
        self.forwards = forwards
        self.preset = preset
        self.workspace = workspace
        self.partitionGrowth = partitionGrowth
        self.firstAgentAnswer = firstAgentAnswer.map {
            Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down))
        }
        self.agentAnsweredInLastRun = agentAnsweredInLastRun
        self.lastBuild = lastBuild
        self.recording = recording
        self.sound = sound
        self.camera = camera
        self.securityKey = securityKey
        self.keepsMacAwake = keepsMacAwake
        self.startsAtLogin = startsAtLogin
        self.watchdog = watchdog
        self.windowsDrivers = windowsDrivers
        self.windowsDriversUndone = windowsDriversUndone
        self.rosetta = rosetta
        self.secureBoot = secureBoot
        self.acceleratedGraphics = acceleratedGraphics
        self.displayCount = displayCount
        self.nestedVirtualization = nestedVirtualization
        self.highDynamicRange = highDynamicRange
        self.fourKiBPages = fourKiBPages
        self.guestNotice = guestNotice
        self.imported = imported
        self.dataDisks = dataDisks
        self.diskBus = diskBus
        self.egress = egress
        self.disc = disc
        self.guestHostName = guestHostName
        self.credentials = credentials
        self.templateSince = templateSince.map(Self.wholeSeconds)
        self.usbDevices = usbDevices
        self.processor = processor ?? ProcessorModel.standard(for: self.engine)
    }

    public var engine: VirtualMachineEngineKind {
        chosenEngine ?? .standard(for: operatingSystem)
    }

    // config.json keeps whole seconds.
    public static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    // What a snapshot records and a memory snapshot's revert puts back (ADR-0079, ADR-0096).
    public var hardware: MachineHardware {
        get {
            MachineHardware(
                cpuCount: cpuCount, memorySize: memorySize, diskSize: diskSize, display: display, processor: processor,
                nestedVirtualization: nestedVirtualization)
        }
        set {
            cpuCount = newValue.cpuCount
            memorySize = newValue.memorySize
            diskSize = newValue.diskSize
            display = newValue.display
            processor = newValue.processor
            nestedVirtualization = newValue.nestedVirtualization
        }
    }

    public func spec(in bundle: MachineBundle) -> VirtualMachineSpec {
        var spec = bootSpec(in: bundle)
        spec.clipboard = clipboard
        spec.dragAndDrop = dragAndDrop
        spec.appLaunchers = appLaunchers
        spec.shares = shares
        spec.shortcuts = shortcuts
        spec.generation = generation
        spec.forwards = forwards.flatMap { $0.isEmpty ? nil : $0 }
        spec.sound = takesSound ? sound ?? .quiet : nil
        spec.camera = takesCamera ? camera ?? .off : nil
        spec.securityKey = securityKey == true && takesSecurityKey ? bundle.securityKey : nil
        spec.keepsMacAwake = keepsMacAwake
        spec.rosetta = rosetta
        spec.acceleratedGraphics = acceleratedGraphics == true || hasAcceleratedGraphics ? true : nil
        spec.displayCount = displayCount
        spec.nestedVirtualization = nestedVirtualization
        // A Linux machine whose 3D acceleration went off keeps the setting for when it is back.
        spec.highDynamicRange = highDynamicRange == true && takesHighDynamicRange ? true : nil
        spec.fourKiBPages = fourKiBPages
        #if DEBUG
            spec.ownGraphicsDriver = DeveloperSecureBoot.keepsOwnGraphicsDriver(self) ? true : nil
        #endif
        spec.egress = egress
        spec.usbDevices = usbDevices.flatMap { $0.isEmpty ? nil : $0 }
        spec.isSandbox = preset == .agentSandbox ? true : nil
        spec.guestKeyboards =
            source?.windows.map { [$0.firstKeyboard] } ?? source?.macOSLocale?.takenKeyboardLayouts
            ?? source?.linuxLocale?.keyboards
        if source?.linuxLocale != nil, source?.image == MachineTemplate.linuxImage.id, firstAgentAnswer == nil {
            spec.guestKeyboardsUnconfirmed = true
        }
        spec.partitionGrowth = partitionGrowth.flatMap { $0.retries ? $0.diskSize : nil }
        // Every library machine has one DVD drive on either engine, empty or not (ADR-0152).
        spec.discDrives = [DiscDrive(disc: disc)]
        // A throwaway clone ends when it stops, so it has nothing to suspend to (ADR-0064).
        spec.suspension = isEphemeral ? nil : bundle.suspension.url
        // A macOS machine's agent installs from the share, an imported Windows or Linux machine's and one installed by
        // hand from its disc; once it answered in a run, the next cold boot is without them (ADR-0093 point 13,
        // ADR-0117, ADR-0147, ADR-0204).
        if operatingSystem != .macOS, takesAgentFromDisc {
            spec.guestToolsDisc = bundle.agentDisc
        }
        spec.setGuestTools(carriesGuestTools ? agentAnsweredInLastRun != true : nil)
        return spec
    }

    // The root disk, then the data disks on its bus; the engine puts each on an NVMe controller of its own.
    private func disks(in bundle: MachineBundle) -> [DiskSpec] {
        let bus = operatingSystem == .linux ? diskBus : nil
        return [DiskSpec(image: bundle.rootDisk, bus: bus)]
            + (dataDisks ?? []).map { DiskSpec(image: bundle.url.appending(path: $0.file), bus: bus) }
    }

    // An imported Linux machine, or one installed by hand, has no seed: a new instance would change the person's
    // system (ADR-0147, ADR-0204).
    private func seedDisk(in bundle: MachineBundle) -> [DiskSpec] {
        takesAgentFromDisc ? [] : [DiskSpec(image: bundle.seed, readOnly: true)]
    }

    private func bootSpec(in bundle: MachineBundle) -> VirtualMachineSpec {
        switch operatingSystem {
        case .linux where engine == .hypervisor, .freeBSD:
            // No TPM, and a clock that counts UTC from each start, as Linux and FreeBSD keep it (ADR-0187, ADR-0207).
            VirtualMachineSpec(
                id: id,
                name: name,
                cpuCount: cpuCount,
                memorySize: memorySize,
                boot: .firmware(
                    FirmwareBoot(code: bundle.firmwareCode, variables: bundle.variableStore, processor: processor)),
                disks: disks(in: bundle) + seedDisk(in: bundle),
                network: network,
                display: display,
                serialConsoleLog: bundle.serialLog,
                guestSystem: operatingSystem
            )
        case .linux:
            VirtualMachineSpec(
                id: id,
                name: name,
                cpuCount: cpuCount,
                memorySize: memorySize,
                boot: .uefi(UEFIBoot(variableStore: bundle.variableStore, secureBoot: secureBoot)),
                machineIdentifierFile: bundle.machineIdentifier,
                disks: disks(in: bundle) + seedDisk(in: bundle),
                network: network,
                display: display,
                serialConsoleLog: bundle.serialLog,
                guestSystem: operatingSystem
            )
        case .macOS:
            VirtualMachineSpec(
                id: id,
                name: name,
                cpuCount: cpuCount,
                memorySize: memorySize,
                boot: .macOS(
                    MacOSBoot(hardwareModel: bundle.hardwareModel, auxiliaryStorage: bundle.auxiliaryStorage)),
                machineIdentifierFile: bundle.machineIdentifier,
                disks: disks(in: bundle),
                network: network,
                display: display,
                guestSystem: operatingSystem
            )
        case .windows:
            VirtualMachineSpec(
                id: id,
                name: name,
                cpuCount: cpuCount,
                memorySize: memorySize,
                boot: .firmware(
                    FirmwareBoot(
                        code: bundle.firmwareCode, variables: bundle.variableStore, tpmState: bundle.tpmState,
                        realTimeClock: bundle.realTimeClock, processor: processor)),
                disks: disks(in: bundle),
                network: network,
                display: display,
                serialConsoleLog: bundle.serialLog,
                guestSystem: operatingSystem
            )
        }
    }

    public func validate() throws {
        try MachineName.validate(name)
        try HostName.validate(hostName)
        if let guestHostName {
            try HostName.validate(guestHostName)
        }
        if processor != nil, engine == .virtualization {
            throw ProcessorModelError.notOnThisEngine
        }
        if let chosenEngine, !VirtualMachineEngineKind.choices(for: operatingSystem).contains(chosenEngine) {
            throw MachineConfigurationError.engineNotForSystem(chosenEngine, operatingSystem)
        }
        try spec(in: MachineBundle(library: URL(filePath: "/"), id: id)).validate()
        guard diskSize >= Self.minimumDiskSize, diskSize % 512 == 0 else {
            throw MachineConfigurationError.invalidDiskSize(diskSize)
        }
        if let dataDisks {
            guard dataDisks.count <= DataDisk.most,
                dataDisks.enumerated().allSatisfy({ $1.file == MachineBundle.dataDiskName($0 + 2) && $1.isValid })
            else { throw MachineConfigurationError.invalidDataDisks }
        }
        if diskBus != nil, operatingSystem != .linux {
            throw MachineConfigurationError.invalidDataDisks
        }
        try snapshotPolicy.validate()
        if let credentials {
            try Self.validate(credentials)
        }
    }

    // One grant per credential, and no placeholder twice.
    static func validate(_ grants: [CredentialGrant]) throws(CredentialError) {
        var credentials: Set<CredentialID> = []
        var placeholders: Set<String> = []
        for grant in grants {
            try grant.validate()
            guard credentials.insert(grant.credential).inserted, placeholders.insert(grant.placeholder).inserted else {
                throw .repeatedGrant(grant.credential.description)
            }
        }
    }

    public static let minimumDiskSize: UInt64 = 4 << 30
    // The largest disk a new machine is given.
    public static let maximumDiskSize: UInt64 = 2048 << 30

    public static func decode(_ data: Data) throws -> MachineConfiguration {
        let migrated = try MachineConfigurationMigration.migrated(data)
        do {
            return try decoder.decode(MachineConfiguration.self, from: migrated)
        } catch {
            throw MachineConfigurationError.unreadable(String(describing: error))
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder.sortedPretty()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// The account cloud-init creates, kept so that the seed can be written again on every start.
public struct GuestAccount: Codable, Hashable, Sendable {
    public var user: String
    public var authorizedKeys: [String]
    // macOS: provisioning turns Remote Login on in the creation's set-up boot (ADR-0080). Linux guests always run SSH.
    public var enablesRemoteLogin: Bool
    // A Linux account given a password at its creation, which its later seeds leave unlocked; absent is none. A macOS or
    // Windows password is the Keychain's (ADR-0215).
    public var hasPassword: Bool?

    public init(
        user: String, authorizedKeys: [String] = [], enablesRemoteLogin: Bool = false, hasPassword: Bool? = nil
    ) {
        self.user = user
        self.authorizedKeys = authorizedKeys
        self.enablesRemoteLogin = enablesRemoteLogin
        self.hasPassword = hasPassword
    }

    // cloud-init gives it passwordless sudo, the answer file puts it in Administrators, and macOS makes its first
    // account an administrator: a program it runs can act as one (ADR-0077 point 3).
    public var isAdministrator: Bool { true }
}

// The host process a machine belongs to: once it exits, the machine stops. The start time tells it from a later
// process with the same identifier.
public struct MachineOwner: Codable, Hashable, Sendable {
    public var processIdentifier: Int32
    public var startedAt: Date

    public init(processIdentifier: Int32, startedAt: Date) {
        self.processIdentifier = processIdentifier
        self.startedAt = Date(timeIntervalSince1970: startedAt.timeIntervalSince1970.rounded(.down))
    }
}

// The machine, and the snapshot of it, that a clone was made from; for a template, since when it was one, which tells
// the machines made from it as it is now from those made before it last changed (ADR-0161). A macOS clone that kept
// its source's machine identifier is a copy in Apple's words (ADR-0176).
public struct MachineOrigin: Codable, Hashable, Sendable {
    public var machine: VirtualMachineID
    public var name: String
    public var snapshot: String?
    public var templateSince: Date?
    public var keptIdentifier: Bool?
    // Every agent's client holds on the clone what it holds on the source, while the source is there (ADR-0203).
    public var sharesAccess: Bool?

    public init(
        machine: VirtualMachineID, name: String, snapshot: String? = nil, templateSince: Date? = nil,
        keptIdentifier: Bool? = nil, sharesAccess: Bool? = nil
    ) {
        self.machine = machine
        self.name = name
        self.snapshot = snapshot
        self.templateSince = templateSince
        self.keptIdentifier = keptIdentifier
        self.sharesAccess = sharesAccess
    }
}

public enum GuestOperatingSystem: String, Codable, Hashable, Sendable, CaseIterable {
    case linux
    case macOS
    case windows
    case freeBSD
}

extension GuestOperatingSystem {
    // As a sentence names it.
    public var spoken: String {
        switch self {
        case .linux: "Linux"
        case .macOS: "macOS"
        case .windows: "Windows"
        case .freeBSD: "FreeBSD"
        }
    }

    // FreeBSD has no virtio socket driver and no build of OSMates' guest agent: its machine is reached by ssh, its
    // screen and its input (ADR-0207).
    public var hasGuestAgent: Bool {
        self != .freeBSD
    }

    public static let noGuestAgentReason =
        "FreeBSD machines run without OSMates' guest agent: reach them with ssh, their screen and their keyboard."
}

// A setting the guest agent carries out, on a system without it (ADR-0207).
public struct NoGuestAgentError: Error, Hashable, Sendable, CustomStringConvertible {
    public var setting: String

    public init(_ setting: String) {
        self.setting = setting
    }

    public var description: String {
        "\(setting) need OSMates' guest agent, which FreeBSD machines run without."
    }
}

public struct ImageSource: Codable, Hashable, Sendable {
    public var image: String
    public var digest: String?
    public var build: String?
    // A macOS machine's restore image's version, and the Mac's macOS at its installation as "27.0.1 (26A434)"; an
    // update inside the guest changes neither, as Apple's iCloud rules go by them (ADR-0132).
    public var version: String?
    public var installedOn: String?
    // A disk image's URL without query and fragment, or its file's name, its format, and the size of the disk it
    // holds (ADR-0090).
    public var location: String?
    public var format: DiskImageFormat?
    public var virtualSize: UInt64?
    // What Windows was installed with (ADR-0115).
    public var windows: WindowsSetup?
    // What a macOS machine's set-up set, and what the guest did not take (ADR-0125).
    public var macOSLocale: MacOSLocale?
    // What a Linux machine's cloud-init was given (ADR-0165).
    public var linuxLocale: LinuxLocale?
    // The Mac's Xcode that the template for Xcode work copied in (ADR-0179).
    public var xcode: XcodeApp?

    public init(
        image: String, digest: String? = nil, build: String? = nil, version: String? = nil, installedOn: String? = nil,
        location: String? = nil, format: DiskImageFormat? = nil, virtualSize: UInt64? = nil,
        windows: WindowsSetup? = nil, macOSLocale: MacOSLocale? = nil, linuxLocale: LinuxLocale? = nil,
        xcode: XcodeApp? = nil
    ) {
        self.image = image
        self.digest = digest
        self.build = build
        self.version = version
        self.installedOn = installedOn
        self.location = location
        self.format = format
        self.virtualSize = virtualSize
        self.windows = windows
        self.macOSLocale = macOSLocale
        self.linuxLocale = linuxLocale
        self.xcode = xcode
    }
}

public struct MachineBundle: Hashable, Sendable {
    public static let pathExtension = "osmate"

    public let url: URL

    public init(library: URL, id: VirtualMachineID) {
        url = library.appending(path: "\(id).\(Self.pathExtension)", directoryHint: .isDirectory)
    }

    public init(url: URL) {
        self.url = url
    }

    public var configuration: URL { url.appending(path: "config.json") }
    public var machineIdentifier: URL { url.appending(path: "machine-identifier.bin") }
    public var variableStore: URL { url.appending(path: "nvram.bin") }
    public var rootDisk: URL { url.appending(path: "disk.img") }
    public var seed: URL { url.appending(path: "cidata.iso") }
    public var serialLog: URL { url.appending(path: "serial.log") }
    public var hardwareModel: URL { url.appending(path: "hardware-model.bin") }
    public var auxiliaryStorage: URL { url.appending(path: "auxiliary-storage.bin") }
    // A Windows machine keeps the firmware it was installed with, whose measurements its TPM has taken.
    public var firmwareCode: URL { url.appending(path: "firmware.fd") }
    public var tpmState: URL { url.appending(path: "tpm", directoryHint: .isDirectory) }
    // A Windows machine's real-time clock, as its offset from the Mac's UTC clock (ADR-0065).
    public var realTimeClock: URL { url.appending(path: "clock") }
    // An imported machine's OSMATES disc, written once at its import and never changed (ADR-0117, ADR-0147).
    public var agentDisc: URL { url.appending(path: "agent.iso") }
    // Disks after the root one, from 2 on (ADR-0147 point 7).
    public func dataDisk(_ number: Int) -> URL { url.appending(path: Self.dataDiskName(number)) }
    public static func dataDiskName(_ number: Int) -> String { "disk-\(number).img" }
    // A clone of a disk an export reads, unlinked once opened (ADR-0147 point 8).
    public func exportClone(_ job: JobID) -> URL { url.appending(path: ".export-\(job).img") }
    // Virtualization.framework's clones of the discs in a running machine's drives, which no share reaches and no copy of
    // the bundle takes; the worker deletes them at an eject and at its end (ADR-0152).
    public var discs: URL { url.appending(path: "discs", directoryHint: .isDirectory) }
    // Linux from an ISO's copy of an ISO from another volume for Virtualization.framework, until it leaves drive 1.
    public var copiedDiscs: URL { url.appending(path: "copied-disc", directoryHint: .isDirectory) }
    // The name is the client's, so only its last component goes into the path, and never `.` or `..`.
    public func copiedDisc(named name: String) -> URL {
        let last = (name as NSString).lastPathComponent
        return copiedDiscs.appending(path: [".", "..", "/", ""].contains(last) ? "disc.iso" : last)
    }

    public func holdsCopiedDisc(_ disc: URL) -> Bool {
        disc.deletingLastPathComponent().standardizedFileURL.pathComponents
            == copiedDiscs.standardizedFileURL.pathComponents
    }
    // In the bundle only while Windows installs.
    public var installationMedia: URL { url.appending(path: "install.iso") }
    public var answerFile: URL { url.appending(path: "unattend.iso") }
    // In the bundle only while macOS installs from a handed IPSW.
    public var restoreImage: URL { url.appending(path: "restore.ipsw") }
    // A creation's record, in its staging bundle until the machine joins the library (ADR-0047).
    public var creationRecord: URL { url.appending(path: "creation.json") }
    // The person's cloud-init user-data, which a clone does not take (ADR-0090).
    public var userData: URL { url.appending(path: "user-data") }
    // A new Linux account's password hash, in a staging bundle only, for a resumed creation (ADR-0215).
    public var passwordHash: URL { url.appending(path: "password-hash") }
    // Held by the worker that runs the machine, or installs into a staging bundle (ADR-0063, ADR-0093).
    public var workerLock: URL { url.appending(path: "worker.lock") }
    // What the next osmatesd does with the machine after an update (ADR-0093).
    public var afterUpdate: URL { url.appending(path: "after-update.json") }
    // The newest picture of the machine's screen, which a stopped machine shows.
    public var thumbnail: URL { url.appending(path: "thumbnail.png") }
    // The security key's passkeys, sealed by this Mac's Secure Enclave: no snapshot, clone or template takes them, and
    // a delete removes them at once (ADR-0199).
    public var securityKey: URL { url.appending(path: "security-key.json") }
    // The machine's own SSH key, which never leaves the Mac, and the guest's host keys pinned at the first connection
    // (ADR-0056). A clone gets neither.
    public var sshFolder: URL { url.appending(path: "ssh", directoryHint: .isDirectory) }
    public var sshIdentity: URL { sshFolder.appending(path: "id_ed25519") }
    public var sshKnownHosts: URL { sshFolder.appending(path: "known_hosts") }
    // The workspace's manifest, the copy of what went into the guest, and what came back, by SHA-256 (ADR-0082). A
    // clone gets none of it.
    public var workspaceFolder: URL { url.appending(path: "workspace", directoryHint: .isDirectory) }
    public var workspaceManifest: URL { workspaceFolder.appending(path: "manifest.json") }
    public var workspaceBaseline: URL { workspaceFolder.appending(path: "baseline", directoryHint: .isDirectory) }
    public var workspaceReturned: URL { workspaceFolder.appending(path: "returned", directoryHint: .isDirectory) }
}

// A disk an import brought besides the root one: its file in the bundle, its size and the source's entry
// (ADR-0147 point 7).
public struct DataDisk: Codable, Hashable, Sendable {
    public var file: String
    public var size: UInt64
    public var from: String

    public init(file: String, size: UInt64, from: String) {
        self.file = file
        self.size = size
        self.from = from
    }

    // 15 come along; the engine attaches at most 27 NVMe controllers.
    public static let most = ImportSurvey.mostOtherDisks

    var isValid: Bool {
        size >= 512 && size % 512 == 0 && size <= MachineConfiguration.maximumDiskSize && !from.isEmpty
            && from.utf8.count <= ImportSurvey.maximumName
    }
}

// The bus of a Linux machine's disks on Virtualization.framework where it is not virtio: NVMe, only on its generic
// platform.
public enum DiskBus: String, Codable, Hashable, Sendable, CaseIterable {
    case nvme
}

// A configuration of an earlier version brought to the current one over its JSON object, whose dates and numbers stay
// as their reader codes them (ADR-0014 point 4, ADR-0094 point 9). Version 1 had one name, which version 2 keeps as the
// name and takes as the host name (ADR-0235).
public enum MachineConfigurationMigration {
    public static func migrate(_ object: inout [String: Any]) throws {
        guard let version = object["version"] as? Int else {
            throw MachineConfigurationError.unreadable("no version")
        }
        guard version <= MachineConfiguration.currentVersion else {
            throw MachineConfigurationError.newerVersion(version)
        }
        guard version >= 1 else { throw MachineConfigurationError.unreadable("version \(version)") }
        if version == 1 {
            guard let name = object["name"] as? String else { throw MachineConfigurationError.unreadable("no name") }
            object["hostName"] = name
            object["version"] = 2
        }
    }

    // The data as the current version, unchanged when it is that already.
    public static func migrated(_ data: Data) throws -> Data {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw MachineConfigurationError.unreadable(String(describing: error))
        }
        guard var object = parsed as? [String: Any] else { throw MachineConfigurationError.unreadable("not an object") }
        if object["version"] as? Int == MachineConfiguration.currentVersion { return data }
        try migrate(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    // Each machine of a list, as the volumes' registry and a template image's config hold them.
    public static func migrate(machinesIn object: inout [String: Any], key: String) throws {
        if var machine = object[key] as? [String: Any] {
            try migrate(&machine)
            object[key] = machine
        } else if let machines = object[key] as? [[String: Any]] {
            object[key] = try machines.map { machine in
                var machine = machine
                try migrate(&machine)
                return machine
            }
        }
    }
}

public enum MachineConfigurationError: Error, Equatable, Sendable {
    case invalidName(String, MachineName.Problem)
    case invalidHostName(String)
    case invalidUser(String)
    case invalidDiskSize(UInt64)
    case invalidDataDisks
    case engineNotForSystem(VirtualMachineEngineKind, GuestOperatingSystem)
    case newerVersion(Int)
    case unreadable(String)
}

extension MachineConfigurationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidName(let name, let problem):
            "\"\(name)\" can't be a machine's name. \(problem)"
        case .invalidHostName(let hostName):
            "\"\(hostName)\" can't be a host name. \(MachineRequestProblem(.hostName, .hostNameNotALabel))"
        case .invalidUser(let name):
            "\"\(name)\" is not a valid account name: start with a lowercase letter or underscore, then use up to "
                + "31 lowercase letters, digits, underscores and hyphens."
        case .invalidDiskSize(let size):
            "\(size) bytes is not a valid disk size: use at least \(MachineConfiguration.minimumDiskSize) bytes, "
                + "in whole 512-byte blocks."
        case .invalidDataDisks:
            "Its other disks are disk-2.img to disk-16.img in order, each of whole 512-byte blocks, on virtio or "
                + "NVMe for Linux only."
        case .engineNotForSystem(let engine, let system):
            "A \(system.rawValue) machine does not run on \(engine.spoken)."
        case .newerVersion(let version):
            "The machine was made by a newer OSMates (configuration version \(version)). Update OSMates to use it."
        case .unreadable(let reason):
            "The machine's configuration cannot be read: \(reason)"
        }
    }
}
