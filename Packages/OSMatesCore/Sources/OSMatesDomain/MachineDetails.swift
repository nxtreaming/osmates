import Foundation

// A library machine as osmatesd reports it to clients and the API publishes it: its settings and what describes it,
// without what osmatesd keeps only for itself in config.json: the file's version, the VM Generation ID, whether the
// agent answered in the last run, a notice the agent has yet to hear, a host name the guest has yet to take (ADR-0169)
// and whether a server's first seed holds its password's hash (ADR-0215).
public struct MachineDetails: Codable, Hashable, Sendable, Identifiable, ConfiguredMachine {
    public var id: VirtualMachineID
    public var name: String
    public var hostName: String
    public var operatingSystem: GuestOperatingSystem
    public var cpuCount: Int
    public var memorySize: UInt64
    public var diskSize: UInt64
    public var network: NetworkAttachment?
    public var display: DisplaySpec?
    public var source: ImageSource?
    public var account: GuestAccount
    public var createdAt: Date
    public var engine: VirtualMachineEngineKind
    public var isEphemeral: Bool
    public var owner: MachineOwner?
    public var ownedByRun: Bool?
    public var origin: MachineOrigin?
    public var clipboard: ClipboardSharing
    public var dragAndDrop: Bool?
    public var appLaunchers: Bool?
    public var shares: [SharedFolder]
    public var shortcuts: ShortcutProfile?
    public var processor: ProcessorModel?
    public var firmware: FirmwareRecord?
    public var creator: String?
    public var snapshotPolicy: SnapshotPolicy
    public var requirements: MachineRequirements?
    public var forwards: [PortForward]?
    public var preset: MachinePreset?
    public var workspace: WorkspaceRecord?
    public var partitionGrowth: PartitionGrowth?
    public var firstAgentAnswer: Date?
    public var lastBuild: AppBuild?
    public var recording: RecordingSetting?
    public var sound: SoundSettings?
    public var camera: CameraSettings?
    public var securityKey: Bool?
    public var keepsMacAwake: Bool?
    public var startsAtLogin: Bool?
    public var watchdog: Bool?
    public var windowsDrivers: WindowsDriverRecord?
    public var windowsDriversUndone: String?
    public var rosetta: Bool?
    public var secureBoot: Bool?
    public var acceleratedGraphics: Bool?
    public var displayCount: Int?
    public var nestedVirtualization: Bool?
    public var highDynamicRange: Bool?
    public var fourKiBPages: Bool?
    public var imported: ImportRecord?
    public var dataDisks: [DataDisk]?
    public var diskBus: DiskBus?
    public var egress: EgressPolicy?
    public var disc: URL?
    public var credentials: [CredentialGrant]?
    public var templateSince: Date?
    public var macOS: MacOSRecord?
    public var pulledFrom: PulledImage?
    public var usbDevices: [USBDeviceKey]?

    public init(_ configuration: MachineConfiguration) {
        id = configuration.id
        name = configuration.name
        hostName = configuration.hostName
        operatingSystem = configuration.operatingSystem
        cpuCount = configuration.cpuCount
        memorySize = configuration.memorySize
        diskSize = configuration.diskSize
        network = configuration.network
        display = configuration.display
        source = configuration.source
        account = configuration.account
        createdAt = configuration.createdAt
        engine = configuration.engine
        isEphemeral = configuration.isEphemeral
        owner = configuration.owner
        ownedByRun = configuration.ownedByRun
        origin = configuration.origin
        clipboard = configuration.clipboard
        dragAndDrop = configuration.dragAndDrop
        appLaunchers = configuration.appLaunchers
        shares = configuration.shares
        shortcuts = configuration.shortcuts
        processor = configuration.processor
        firmware = configuration.firmware
        creator = configuration.creator
        snapshotPolicy = configuration.snapshotPolicy
        requirements = configuration.requirements
        forwards = configuration.forwards
        preset = configuration.preset
        workspace = configuration.workspace
        partitionGrowth = configuration.partitionGrowth
        firstAgentAnswer = configuration.firstAgentAnswer
        lastBuild = configuration.lastBuild
        recording = configuration.recording
        sound = configuration.sound
        camera = configuration.camera
        securityKey = configuration.securityKey
        keepsMacAwake = configuration.keepsMacAwake
        startsAtLogin = configuration.startsAtLogin
        watchdog = configuration.watchdog
        windowsDrivers = configuration.windowsDrivers
        windowsDriversUndone = configuration.windowsDriversUndone
        rosetta = configuration.rosetta
        secureBoot = configuration.secureBoot
        // A Windows machine says whether it has 3D, which its configuration leaves out while it is on (ADR-0193).
        acceleratedGraphics =
            configuration.operatingSystem == .windows && configuration.takesAcceleratedGraphics
            ? configuration.isAcceleratedGraphicsOn : configuration.acceleratedGraphics
        displayCount = configuration.displayCount
        nestedVirtualization = configuration.nestedVirtualization
        highDynamicRange = configuration.highDynamicRange
        fourKiBPages = configuration.fourKiBPages
        imported = configuration.imported
        dataDisks = configuration.dataDisks
        diskBus = configuration.diskBus
        egress = configuration.egress
        disc = configuration.disc
        credentials = configuration.credentials
        templateSince = configuration.templateSince
        macOS = configuration.macOS
        pulledFrom = configuration.pulledFrom
        usbDevices = configuration.usbDevices
    }
}

// What a machine's configuration and its details answer alike.
public protocol ConfiguredMachine {
    var id: VirtualMachineID { get }
    var name: String { get }
    var hostName: String { get }
    var operatingSystem: GuestOperatingSystem { get }
    var cpuCount: Int { get }
    var memorySize: UInt64 { get }
    var diskSize: UInt64 { get }
    var network: NetworkAttachment? { get }
    var display: DisplaySpec? { get }
    var acceleratedGraphics: Bool? { get }
    var nestedVirtualization: Bool? { get }
    var source: ImageSource? { get }
    var engine: VirtualMachineEngineKind { get }
    var isEphemeral: Bool { get }
    var origin: MachineOrigin? { get }
    var processor: ProcessorModel? { get }
    var snapshotPolicy: SnapshotPolicy { get }
    var sound: SoundSettings? { get }
    var egress: EgressPolicy? { get }
    var imported: ImportRecord? { get }
    var credentials: [CredentialGrant]? { get }
    var templateSince: Date? { get }
    var macOS: MacOSRecord? { get }
    var appLaunchers: Bool? { get }
}

extension ConfiguredMachine {
    public var isTemplate: Bool {
        templateSince != nil
    }

    public var takesRosetta: Bool {
        operatingSystem == .linux && engine.has(.rosetta, for: operatingSystem)
    }

    public var takesSecureBoot: Bool {
        operatingSystem == .linux && engine.has(.secureBoot, for: operatingSystem)
    }

    // Linux on either engine and Windows on the OSMates engine, with a display (ADR-0193).
    public var takesAcceleratedGraphics: Bool {
        engine.has(.acceleratedGraphics, for: operatingSystem) && display != nil
    }

    // The person's choice, or the system's default when the configuration has none.
    public var isAcceleratedGraphicsOn: Bool {
        acceleratedGraphics ?? operatingSystem.acceleratedGraphicsByDefault
    }

    // Made from a desktop template or installed by hand, which run on the OSMates engine unless the person chose
    // otherwise (ADR-0223).
    public var isLinuxDesktop: Bool {
        guard operatingSystem == .linux, let image = source?.image, let template = MachineTemplate.named(image) else {
            return false
        }
        return template.isDesktop || template.source == .installerDisc
    }

    public var hasAcceleratedGraphics: Bool {
        isAcceleratedGraphicsOn && takesAcceleratedGraphics
    }

    // Whether this Mac offers it is the engine's, in `ResourceLimits` (ADR-0205).
    public var takesNestedVirtualization: Bool {
        engine.takesNestedVirtualization(operatingSystem)
    }

    // As `VirtualMachineSpec.takesHighDynamicRange`: the engine's GPUs and Virtualization.framework's accelerated one
    // give an EDID.
    public var takesHighDynamicRange: Bool {
        display != nil && (engine == .hypervisor || hasAcceleratedGraphics)
    }

    // Settings have lines of their own in `vm info`, so they stay out, and so do the memory snapshots 3D rules out on
    // Linux (ADR-0248).
    public var engineFacts: EngineFacts {
        engineFacts(on: .everyFeature)
    }

    // On this Mac, whose macOS may lack what one engine needs (ADR-0221, ADR-0223).
    public func engineFacts(on macOS: HostMacOS) -> EngineFacts {
        EngineFacts(
            engine: engine, system: operatingSystem, settingsOn: [], adding: takesSound ? [.sound] : [],
            removing: hasAcceleratedGraphics && !savesMemoryWithGPUStopped ? [.memorySnapshots] : [], macOS: macOS)
    }

    public var chosenEngineFacts: EngineFacts? {
        chosenEngineFacts(on: .everyFeature)
    }

    // What the engine changes on this Mac, whose macOS may lack a feature of one (ADR-0221, ADR-0223).
    public func chosenEngineFacts(on macOS: HostMacOS) -> EngineFacts? {
        guard VirtualMachineEngineKind.choices(for: operatingSystem).count > 1 else { return nil }
        var facts = engineFacts(on: macOS).distinguishing(for: operatingSystem, macOS: macOS)
        // A desktop has sound on either engine (ADR-0144 point 10, ADR-0223).
        if isLinuxDesktop, MachineTemplate.named(source?.image ?? "")?.isDesktop == true {
            facts.has.removeAll { $0 == .sound }
        }
        return facts
    }

    // Machine Settings offers the count only where the guest draws every display, on a Mac of this macOS; `vm set`
    // takes it on the engine wherever the spec does (ADR-0188). Elsewhere every surface says why the machine has one
    // (ADR-0226).
    public func displayCountAvailability(on macOS: HostMacOS) -> DisplayCountAvailability {
        DisplayCountAvailability.of(
            engine: engine, system: operatingSystem, hasDisplay: display != nil, accelerated: hasAcceleratedGraphics,
            macOS: macOS)
    }

    public func offersDisplayCount(on macOS: HostMacOS) -> Bool {
        displayCountAvailability(on: macOS).isOffered
    }

    // Machine Settings offers HDR only where the guest's driver draws it and the Mac's screen shows EDR; `vm set` takes
    // it wherever the spec does (ADR-0206).
    public func offersHighDynamicRange(screenShowsExtendedRange: Bool) -> Bool {
        takesHighDynamicRange && screenShowsExtendedRange && operatingSystem.displayDriverDrawsHighDynamicRange
    }

    public var takesSound: Bool {
        engine.takesSound(operatingSystem) || sound != nil
    }

    public var takesCamera: Bool {
        engine.takesCamera(operatingSystem)
    }

    public var takesSecurityKey: Bool {
        engine.has(.securityKey, for: operatingSystem)
    }

    // Windows on the OSMates engine, whose apps show in windows of their own (ADR-0249 point 15).
    public var takesAppLaunchers: Bool {
        AppLaunchers.takes(system: operatingSystem, engine: engine, hasDisplay: display != nil)
    }

    public var hasAppLaunchers: Bool {
        takesAppLaunchers && appLaunchers != false
    }

    public var egressPolicy: EgressPolicy {
        egress ?? .open
    }

    // Imported or installed by hand: no seed, whose cloud-init would change the person's system (ADR-0147, ADR-0204).
    public var takesAgentFromDisc: Bool {
        imported != nil || (source?.image == MachineTemplate.linuxISOID && origin == nil)
    }

    public var carriesGuestTools: Bool {
        operatingSystem == .macOS || takesAgentFromDisc
    }

    public var grants: [CredentialGrant] {
        credentials ?? []
    }

    // What a snapshot records and a memory snapshot's revert puts back (ADR-0079, ADR-0096).
    public var hardware: MachineHardware {
        MachineHardware(
            cpuCount: cpuCount, memorySize: memorySize, diskSize: diskSize, display: display, processor: processor,
            nestedVirtualization: nestedVirtualization)
    }

    // A request smaller than its image's disk takes the image's size (ADR-0090).
    public var tookTheImageSize: Bool {
        source?.virtualSize.map { MachineRequest.diskSize(forImage: $0) == diskSize } ?? false
    }

    // Snapshots retention leaves however many of their kind there are (ADR-0133).
    public var sparedSnapshots: Set<UUID> {
        Set([macOS?.wayBack?.id].compactMap(\.self))
    }

    // A network osmatesd keeps by name; nil on NAT or a network of the worker's own.
    public var daemonNetwork: NetworkSpec? {
        guard case .vmnet(let network, .daemon, _) = network else { return nil }
        return network
    }
}
