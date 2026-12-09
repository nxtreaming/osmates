import Foundation

public struct VirtualMachineSpec: Codable, Hashable, Sendable, Identifiable {
    public var id: VirtualMachineID
    public var name: String
    public var cpuCount: Int
    public var memorySize: UInt64
    public var boot: BootMethod
    // Created on the first start and reused, so the guest sees the same machine every time (ADR-0014).
    public var machineIdentifierFile: URL?
    public var disks: [DiskSpec]
    // DVD drives, apart from the disks, on the engine's ports 4 to 8 or Virtualization.framework's xHCI controller; a
    // spec file may leave them out, which is none (ADR-0152).
    public var discDrives: [DiscDrive]?
    // Whether a run on Virtualization.framework has the xHCI controller its discs and passthrough USB devices go on:
    // osmatesd decides it at a cold start, and a restore takes the saved run's, which its memory holds (ADR-0152,
    // ADR-0191).
    public var discController: Bool?
    public var network: NetworkAttachment?
    public var display: DisplaySpec?
    // A machine's displays on the engine, each a scanout of its virtio GPU; a spec file may leave it out, which is one
    // (ADR-0188).
    public var displayCount: Int?
    // An EDID that says HDR10, and a window that shows a 16-bit floating-point scanout in EDR; absent is off
    // (ADR-0206).
    public var highDynamicRange: Bool?
    public var serialConsoleLog: URL?
    // What the machine resumes from instead of booting (ADR-0013, ADR-0064).
    public var savedState: SavedStateSource?
    // Where a suspend saves the machine; without it, a quit can only shut the machine down (ADR-0064, ADR-0091).
    public var suspension: URL?
    // Only a macOS creation's set-up boot carries it (ADR-0080).
    public var provisioning: GuestProvisioning?
    // Only an installer's boot carries it (ADR-0156, ADR-0173).
    public var consoleInput: ConsoleInput?
    // Which of the app's guest agents the guest gets (ADR-0040). A spec file may leave it out; the agent then says.
    public var guestSystem: GuestOperatingSystem?
    // A spec file may leave it out, which is off (ADR-0045).
    public var clipboard: ClipboardSharing?
    // A spec file may leave it out, which is on (ADR-0243).
    public var dragAndDrop: Bool?
    // A spec file may leave it out, which is on where the machine takes them (ADR-0249 point 15).
    public var appLaunchers: Bool?
    // A spec file may leave it out, which is none (ADR-0043).
    public var shares: [SharedFolder]?
    // A spec file may leave it out, which is Mac Style for a Windows or Linux guest (ADR-0054).
    public var shortcuts: ShortcutProfile?
    // The VM Generation ID the engine gives the guest; without one it has no generation device (ADR-0064).
    public var generation: MachineGeneration?
    // A spec file may leave it out, which is none (ADR-0084).
    public var forwards: [PortForward]?
    // The disk size the guest's system volume is to fill, which the worker asks its agent for (ADR-0088).
    public var partitionGrowth: UInt64?
    // Whether this run carries the first-run tools: a macOS guest's MacGuestTools share, or an imported Windows or
    // Linux machine's OSMATES disc. A spec file may leave it out, which gives a macOS guest the share (ADR-0093,
    // ADR-0117, ADR-0147).
    public var guestTools: Bool?
    // The disc an imported Windows or Linux machine carries while `guestTools` is on, last of its disks: an optical
    // disc on the engine, a read-only disk on Virtualization.framework (ADR-0117, ADR-0147).
    public var guestToolsDisc: URL?
    // An engine or a macOS machine's, which a spec file may leave out for muted with the microphone off. A Linux guest on
    // Virtualization.framework has the sound device only with it, since its kernel needs virtio_snd (ADR-0099,
    // ADR-0144).
    public var sound: SoundSettings?
    // An engine machine's camera, which a spec file may leave out for off (ADR-0198).
    public var camera: CameraSettings?
    // An engine machine's security key while it is on: its sealed passkeys in the bundle, which only a library
    // machine has (ADR-0199).
    public var securityKey: URL?
    // A spec file may leave it out, which lets the Mac sleep (ADR-0109).
    public var keepsMacAwake: Bool?
    // The KLID of the keyboard Windows was installed with first (ADR-0115), the Apple layouts a macOS set-up chose
    // (ADR-0125), or the xkeyboard-config layouts a Linux machine's cloud-init was given (ADR-0165); nil for a machine
    // OSMates did not set up, which the worker types on US for when the guest cannot tell its layout.
    public var guestKeyboards: [String]?
    // A Linux machine from a disk image whose agent never answered: the image may lack cloud-init, so the worker
    // takes guestKeyboards as the guest's only once its agent answers (ADR-0165).
    public var guestKeyboardsUnconfirmed: Bool?
    // A Windows machine on the engine without its virtio GPU, on Windows' basic display; a spec file may leave it out,
    // which has the GPU (ADR-0114).
    public var basicDisplay: Bool?
    // The app's Windows driver set the worker installs once the agent answers, after the snapshot named (ADR-0114).
    public var windowsDriverPass: WindowsDriverPass?
    // Rosetta for Linux's share, for a Linux guest of Virtualization.framework; a spec file may leave it out, which is
    // none (ADR-0134).
    public var rosetta: Bool?
    // What a run on Virtualization.framework plays and records: osmatesd writes it at each launch, and it holds for the
    // run (ADR-0144).
    public var frameworkSound: FrameworkSound?
    // The machine's egress policy; a spec file may leave it out, which is open (ADR-0086).
    public var egress: EgressPolicy?
    // Where the worker appends the egress log of a run that limits its network; nil keeps none.
    public var egressLog: URL?
    // The path the snapshot's memory it resumes from was saved on, from the snapshot's record, without which the
    // memory is not restored; a suspension's record says its own.
    public var savedNetworkPath: SavedNetworkPath?
    // The app's virgl GPU in place of the framework's display; a spec file may leave it out (ADR-0157).
    public var acceleratedGraphics: Bool?
    // The USB devices the run attaches whenever macOS gives them to OSMates; a spec file may leave them out, which is
    // none (ADR-0191).
    public var usbDevices: [USBDeviceKey]?
    // An agent sandbox's run, which takes no USB device that could reach a network around its filter; a spec file may
    // leave it out (ADR-0086 decision 17, ADR-0191).
    public var isSandbox: Bool?
    // The guest runs its own hypervisor, on a Mac that offers it; a spec file may leave it out, which is off
    // (ADR-0205).
    public var nestedVirtualization: Bool?
    // The engine maps a Linux guest's addresses in 4 KiB pages where its accelerated GPU has the host-visible region,
    // as a 3D driver without BLOB_ALIGNMENT needs; a spec file may leave it out, which is the Mac's 16 KiB. A Windows
    // guest's GPU has them either way (ADR-0193 point 7).
    public var fourKiBPages: Bool?
    #if DEBUG
        // A Debug build's Windows clone with Secure Boot off runs its developer's own 3D driver, which no boot's driver
        // step touches (ADR-0193 point 11).
        public var ownGraphicsDriver: Bool?
    #endif

    public init(
        id: VirtualMachineID = VirtualMachineID(),
        name: String,
        cpuCount: Int,
        memorySize: UInt64,
        boot: BootMethod,
        machineIdentifierFile: URL? = nil,
        disks: [DiskSpec] = [],
        discDrives: [DiscDrive]? = nil,
        network: NetworkAttachment? = nil,
        display: DisplaySpec? = nil,
        displayCount: Int? = nil,
        highDynamicRange: Bool? = nil,
        serialConsoleLog: URL? = nil,
        savedState: SavedStateSource? = nil,
        suspension: URL? = nil,
        provisioning: GuestProvisioning? = nil,
        consoleInput: ConsoleInput? = nil,
        guestSystem: GuestOperatingSystem? = nil,
        clipboard: ClipboardSharing? = nil,
        shares: [SharedFolder]? = nil,
        shortcuts: ShortcutProfile? = nil,
        generation: MachineGeneration? = nil,
        forwards: [PortForward]? = nil,
        partitionGrowth: UInt64? = nil,
        guestTools: Bool? = nil,
        guestToolsDisc: URL? = nil,
        sound: SoundSettings? = nil,
        camera: CameraSettings? = nil,
        securityKey: URL? = nil,
        keepsMacAwake: Bool? = nil,
        guestKeyboards: [String]? = nil,
        basicDisplay: Bool? = nil,
        windowsDriverPass: WindowsDriverPass? = nil,
        rosetta: Bool? = nil,
        frameworkSound: FrameworkSound? = nil,
        egress: EgressPolicy? = nil,
        egressLog: URL? = nil,
        savedNetworkPath: SavedNetworkPath? = nil,
        acceleratedGraphics: Bool? = nil,
        nestedVirtualization: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.boot = boot
        self.machineIdentifierFile = machineIdentifierFile
        self.disks = disks
        self.discDrives = discDrives
        self.network = network
        self.display = display
        self.displayCount = displayCount
        self.highDynamicRange = highDynamicRange
        self.serialConsoleLog = serialConsoleLog
        self.savedState = savedState
        self.suspension = suspension
        self.provisioning = provisioning
        self.consoleInput = consoleInput
        self.guestSystem = guestSystem
        self.clipboard = clipboard
        self.shares = shares
        self.shortcuts = shortcuts
        self.generation = generation
        self.forwards = forwards
        self.partitionGrowth = partitionGrowth
        self.guestTools = guestTools
        self.guestToolsDisc = guestToolsDisc
        self.sound = sound
        self.camera = camera
        self.securityKey = securityKey
        self.keepsMacAwake = keepsMacAwake
        self.guestKeyboards = guestKeyboards
        self.basicDisplay = basicDisplay
        self.windowsDriverPass = windowsDriverPass
        self.rosetta = rosetta
        self.frameworkSound = frameworkSound
        self.egress = egress
        self.egressLog = egressLog
        self.savedNetworkPath = savedNetworkPath
        self.acceleratedGraphics = acceleratedGraphics
        self.nestedVirtualization = nestedVirtualization
    }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw VirtualMachineSpecError.emptyName }
        guard cpuCount >= 1 else { throw VirtualMachineSpecError.invalidCPUCount(cpuCount) }
        guard memorySize >= Self.minimumMemorySize else {
            throw VirtualMachineSpecError.insufficientMemory(memorySize)
        }
        switch boot {
        case .uefi, .macOS:
            guard !disks.isEmpty else { throw VirtualMachineSpecError.noBootDisk }
        case .firmware(let boot):
            // The identifier is the machine's SMBIOS UUID (ADR-0039).
            guard id.rawValue.isUsableSystemUUID else { throw VirtualMachineSpecError.invalidIdentifier(id) }
            guard let processor = boot.processor else { throw VirtualMachineSpecError.noProcessor }
            do {
                try processor.validate()
            } catch let error as ProcessorModelError {
                throw VirtualMachineSpecError.invalidProcessor(error)
            }
        case .linuxKernel:
            break
        }
        if case .macOS = boot, display == nil {
            throw VirtualMachineSpecError.noDisplay
        }
        do {
            try DiscDrive.validate(discDrives ?? [])
        } catch {
            throw VirtualMachineSpecError.invalidDiscDrives(error)
        }
        try provisioning?.validate()
        try validateRecovery()
        try consoleInput?.validate()
        if consoleInput != nil, serialConsoleLog == nil {
            throw VirtualMachineSpecError.invalidConsoleInput("console")
        }
        if savedState == .suspension, suspension == nil {
            throw VirtualMachineSpecError.noSuspensionPlace
        }
        if case .vmnet(let network, _, _) = network {
            do {
                try network.validate()
            } catch let error as NetworkSpecError {
                throw VirtualMachineSpecError.invalidNetwork(error)
            }
        }
        do {
            try display?.validate(engine: boot.engine, system: guestSystem)
            if let displayCount {
                guard takesDisplayCount else {
                    throw DisplayError.countUnavailable(oneDisplayReason(on: .everyFeature))
                }
                guard DisplaySpec.counts.contains(displayCount) else {
                    throw DisplayError.unsupportedCount(displayCount)
                }
            }
            if highDynamicRange == true, !takesHighDynamicRange {
                throw DisplayError.highDynamicRangeUnavailable
            }
        } catch let error as DisplayError {
            throw VirtualMachineSpecError.invalidDisplay(error)
        }
        do {
            try clipboard?.validate(for: guestSystem)
        } catch let error as ClipboardError {
            throw VirtualMachineSpecError.invalidClipboard(error)
        }
        // Only the engine has a camera, and a spec file names the Mac's as `vm set` does (ADR-0198).
        if let camera {
            guard takesCamera || !camera.on else { throw CameraError.notOnThisMachine }
            if let device = camera.device {
                try CameraSettings.validate(device: device)
            }
        }
        if shortcuts != nil {
            do {
                try ShortcutProfile.validate(for: system)
            } catch let error as ShortcutProfileError {
                throw VirtualMachineSpecError.invalidShortcuts(error)
            }
        }
        if let shares, !shares.isEmpty {
            do {
                try SharedFolder.validate(shares)
            } catch let error as SharedFolderError {
                throw VirtualMachineSpecError.invalidShares(error)
            }
        }
        if let forwards {
            do {
                try PortForward.validate(forwards)
            } catch {
                throw VirtualMachineSpecError.invalidForwards(error)
            }
        }
        if rosetta == true, !takesRosetta {
            throw VirtualMachineSpecError.invalidRosetta(.notOnThisMachine)
        }
        if acceleratedGraphics == true, !hasAcceleratedGraphics {
            throw VirtualMachineSpecError.invalidAcceleratedGraphics(.notOnThisMachine)
        }
        if securityKey != nil, !takesSecurityKey {
            throw VirtualMachineSpecError.invalidSecurityKey(.notOnThisMachine)
        }
        if nestedVirtualization == true, !takesNestedVirtualization {
            throw VirtualMachineSpecError.invalidNestedVirtualization(.notOnMacOS)
        }
        try validateWindowsDisplayAndDrivers()
        if guestToolsDisc != nil, boot.engine != .hypervisor, !isLinuxOnUEFI {
            throw VirtualMachineSpecError.guestToolsDiscNotHere
        }
        // Virtualization.framework's NVMe controller is its generic platform's only.
        if disks.contains(where: { $0.bus == .nvme }) {
            switch boot {
            case .uefi, .linuxKernel: break
            case .macOS, .firmware: throw VirtualMachineSpecError.nvmeNotHere
            }
        }
    }

    // A macOS machine's run in macOS Recovery, which boots its disk: no saved memory, installation or set-up boot
    // (ADR-0237).
    public var startsInRecovery: Bool {
        get {
            if case .macOS(let boot) = boot { boot.startsInRecovery == true } else { false }
        }
        set {
            guard case .macOS(var macOS) = boot else { return }
            macOS.startsInRecovery = newValue ? true : nil
            boot = .macOS(macOS)
        }
    }

    private func validateRecovery() throws {
        guard case .macOS(let boot) = boot, boot.startsInRecovery == true else { return }
        guard boot.restoreImage == nil, provisioning == nil else { throw VirtualMachineSpecError.recoveryOnSetUp }
        guard savedState == nil else { throw VirtualMachineSpecError.recoveryFromSavedMemory }
    }

    private var isLinuxOnUEFI: Bool {
        if case .uefi = boot { guestSystem == .linux } else { false }
    }

    private func validateWindowsDisplayAndDrivers() throws {
        let isWindowsOnEngine = boot.engine == .hypervisor && guestSystem == .windows
        if basicDisplay == true {
            guard isWindowsOnEngine else { throw VirtualMachineSpecError.basicDisplayNotHere }
            guard display != nil else { throw VirtualMachineSpecError.basicDisplayWithoutDisplay }
            guard windowsDriverPass == nil else { throw VirtualMachineSpecError.driversOnBasicDisplay }
        }
        if windowsDriverPass != nil, !isWindowsOnEngine {
            throw VirtualMachineSpecError.driversNotHere
        }
    }

    // Sets `guestTools`, and keeps the guest tools' disc exactly when it is on, so that a restore's drives and disks are
    // the ones its state was saved with (ADR-0117): on the engine a required drive after the person's, on
    // Virtualization.framework a read-only disk last, as the seed is (ADR-0147, ADR-0152).
    public mutating func setGuestTools(_ value: Bool?) {
        guestTools = value
        guard let guestToolsDisc else { return }
        disks.removeAll { $0.image == guestToolsDisc }
        discDrives?.removeAll { $0.required && $0.disc == guestToolsDisc }
        guard value == true else { return }
        if boot.engine == .hypervisor {
            discDrives = (discDrives ?? []) + [DiscDrive(disc: guestToolsDisc, isRequired: true)]
        } else {
            disks.append(DiskSpec(image: guestToolsDisc, readOnly: true))
        }
    }

    // Whether a disc goes in or out while a run of it goes on: any drive on the engine; on Virtualization.framework a
    // drive on the xHCI controller the run starts with, which a macOS machine, one with a display and one with a disc at
    // start get, and saved memory restores with as it was saved. A Linux guest without its xHCI driver cannot load
    // saved memory with one (ADR-0079 point 13, ADR-0152).
    public var takesDiscsWhileRunning: Bool {
        guard let discDrives, !discDrives.isEmpty else { return false }
        if case .firmware = boot { return true }
        return hasFrameworkUSBController
    }

    // The xHCI controller of a run on Virtualization.framework, for a machine with disc drives or remembered USB
    // devices: a macOS machine, one with a display, and one that starts with a disc or a remembered device get it
    // (ADR-0152 point 4, ADR-0191).
    public var hasFrameworkUSBController: Bool {
        guard boot.engine == .virtualization, discDrives?.isEmpty == false || usbDevices?.isEmpty == false else {
            return false
        }
        if case .macOS = boot { return discController ?? true }
        return discController
            ?? (display != nil || discDrives?.contains { $0.disc != nil } == true || usbDevices?.isEmpty == false)
    }

    // A display that is not Windows' basic display (ADR-0114).
    public var hasVirtioGPU: Bool {
        display != nil && basicDisplay != true
    }

    // A display whose GPU can offer more scanouts: the engine's (ADR-0188), and a Linux display on Apple
    // Virtualization, whose accelerated GPU has them; the count stays while 3D acceleration is off, for when it is on
    // (ADR-0226).
    public var takesDisplayCount: Bool {
        display != nil && (boot.engine == .hypervisor || takesAcceleratedGraphics)
    }

    // Whether the machine shows more than one display on a Mac of this macOS, and why not (ADR-0226).
    public func displayCountAvailability(on macOS: HostMacOS) -> DisplayCountAvailability {
        DisplayCountAvailability.of(
            engine: boot.engine, system: isLinux ? .linux : guestSystem, hasDisplay: display != nil,
            accelerated: hasAcceleratedGraphics, macOS: macOS)
    }

    // Why the machine keeps one display, which `vm set --displays` says when it refuses more (ADR-0226).
    public func oneDisplayReason(on macOS: HostMacOS) -> OneDisplayReason {
        displayCountAvailability(on: macOS).reason ?? .noDisplay
    }

    // The run's GPU draws the count: the engine's, or Apple Virtualization's accelerated one.
    private var drawsDisplayCount: Bool {
        hasVirtioGPU && takesDisplayCount && (boot.engine == .hypervisor || hasAcceleratedGraphics)
    }

    // A display whose GPU gives an EDID: the engine's, or Virtualization.framework's accelerated one (ADR-0206).
    public var takesHighDynamicRange: Bool {
        display != nil && (boot.engine == .hypervisor || hasAcceleratedGraphics)
    }

    // The displays this run shows: a run on the basic display has the firmware's one (ADR-0114, ADR-0188), and one on
    // Apple Virtualization without 3D acceleration the framework's one (ADR-0226).
    public var displays: Int {
        guard display != nil else { return 0 }
        return drawsDisplayCount ? displayCount ?? 1 : 1
    }

    // The GPU has 4 scanouts for the whole run, each a port a display connects to, where the guest draws every scanout:
    // the engine's GPUs, and Apple Virtualization's accelerated one, which a Mac before macOS 27 runs without, showing
    // display 0 alone; `displays` of them are connected (ADR-0226).
    public var hasDisplayPorts: Bool {
        guard drawsDisplayCount else { return false }
        return boot.engine == .virtualization || guestSystem?.displayDriverDrawsEveryScanout == true
    }

    // On a Mac of this macOS, which a run on Apple Virtualization needs to be macOS 27 for its accelerated GPU.
    public func hasDisplayPorts(on macOS: HostMacOS) -> Bool {
        hasDisplayPorts && (boot.engine == .hypervisor || macOS.has(.linuxGraphicsOnVirtualization))
    }

    // The GPU's scanouts.
    public var scanouts: Int {
        hasDisplayPorts ? DisplaySpec.counts.upperBound : displays
    }

    // Displays are counted from 0. A machine with ports takes any of them, as full screen on all displays connects
    // ports past its count; the running machine refuses one without a monitor (ADR-0226).
    public func checkDisplay(_ index: Int) throws {
        guard (0..<max(scanouts, 1)).contains(index) else {
            throw DisplayError.noSuchDisplay(index: index, count: max(displays, 1))
        }
    }

    // A kernel booted directly is Linux whether the spec names it or not.
    public var isLinux: Bool {
        switch boot {
        case .linuxKernel: guestSystem == nil || guestSystem == .linux
        case .uefi, .firmware: guestSystem == .linux
        case .macOS: false
        }
    }

    public var takesRosetta: Bool {
        isLinux && boot.engine.has(.rosetta, for: .linux)
    }

    // A Linux or Windows display on an engine whose accelerated GPU can draw it (ADR-0193).
    public var takesAcceleratedGraphics: Bool {
        guard display != nil else { return false }
        if isLinux { return boot.engine.has(.acceleratedGraphics, for: .linux) }
        return guestSystem == .windows && boot.engine.has(.acceleratedGraphics, for: .windows)
    }

    // A spec carries the setting only when it is on: a library machine's configuration fills in its system's default.
    public var hasAcceleratedGraphics: Bool {
        acceleratedGraphics == true && takesAcceleratedGraphics
    }

    // Whether the Mac offers it, each engine checks as it makes the machine (ADR-0205).
    public var takesNestedVirtualization: Bool {
        boot.engine.takesNestedVirtualization(system)
    }

    public var takesSound: Bool {
        boot.engine.takesSound(system) || sound != nil
    }

    public var takesCamera: Bool {
        boot.engine.takesCamera(system)
    }

    public var takesSecurityKey: Bool {
        boot.engine.has(.securityKey, for: system)
    }

    // A spec file's `vm info` has no lines for its settings, so its facts name those it turns on.
    public var engineFacts: EngineFacts {
        var on: Set<MachineCapability> = []
        if rosetta == true, takesRosetta { on.insert(.rosetta) }
        if hasAcceleratedGraphics { on.insert(.acceleratedGraphics) }
        if camera?.on == true, takesCamera { on.insert(.camera) }
        if securityKey != nil, takesSecurityKey { on.insert(.securityKey) }
        if case .uefi(let uefi) = boot, uefi.secureBoot == true { on.insert(.secureBoot) }
        if nestedVirtualization == true, takesNestedVirtualization { on.insert(.nestedVirtualization) }
        return EngineFacts(
            engine: boot.engine, system: system ?? .linux, settingsOn: on, adding: sound != nil ? [.sound] : [],
            removing: hasAcceleratedGraphics && guestSystem != .windows ? [.memorySnapshots] : [])
    }

    public static let minimumMemorySize: UInt64 = 128 * 1024 * 1024

    // The saved state the machine resumes from, if any.
    public var savedStateFiles: SavedStateFiles? {
        switch savedState {
        case .snapshot(let folder): SavedStateFiles(url: folder)
        case .suspension: suspension.map { SuspensionFiles(url: $0).savedState }
        case nil: nil
        }
    }

    public var egressPolicy: EgressPolicy {
        egress ?? .open
    }

    // The path a run of this spec takes as it begins from its disk.
    public var egressPathAtStart: EgressPath {
        EgressPath.atStart(engine: boot.engine, policy: egressPolicy)
    }

    // A macOS boot runs macOS whether the spec names it or not, which the keyboard and the window's menus go by.
    public var system: GuestOperatingSystem? {
        if case .macOS = boot { .macOS } else { guestSystem }
    }
}

// Explicit, so that a suspension's folder, which the worker deletes once it read it, is never taken for a snapshot's.
public enum SavedStateSource: Codable, Hashable, Sendable {
    // A snapshot's folder, which stays.
    case snapshot(URL)
    // The spec's suspension place.
    case suspension
}

public enum BootMethod: Hashable, Sendable {
    case linuxKernel(LinuxKernelBoot)
    case uefi(UEFIBoot)
    case macOS(MacOSBoot)
    // UEFI firmware on OSMates' own engine (ADR-0018), the way Windows will boot.
    case firmware(FirmwareBoot)

    public var engine: VirtualMachineEngineKind {
        if case .firmware = self { .hypervisor } else { .virtualization }
    }
}

public enum VirtualMachineEngineKind: String, Codable, Hashable, Sendable, CaseIterable {
    // Apple's Virtualization framework.
    case virtualization
    // OSMates' engine on Hypervisor.framework.
    case hypervisor
}

public struct FirmwareBoot: Codable, Hashable, Sendable {
    // The firmware, mapped read-only.
    public var code: URL
    // The machine's own variable store, which the firmware writes.
    public var variables: URL
    // Where the machine's TPM 2.0 keeps its state (ADR-0022); without it the machine has no TPM.
    public var tpmState: URL?
    // Where the real-time clock keeps what the guest set it to (ADR-0065); without it the clock counts UTC from each
    // start.
    public var realTimeClock: URL?
    // What the guest is told of its processor, in SMBIOS and every vCPU's MIDR_EL1; a machine without one does not
    // start (ADR-0096).
    public var processor: ProcessorModel?

    public init(
        code: URL, variables: URL, tpmState: URL? = nil, realTimeClock: URL? = nil, processor: ProcessorModel? = nil
    ) {
        self.code = code
        self.variables = variables
        self.tpmState = tpmState
        self.realTimeClock = realTimeClock
        self.processor = processor
    }
}

// One key names the method, such as {"uefi": {...}}; an unknown method is an error, not ignored.
extension BootMethod: Codable {
    private struct MethodKey: CodingKey {
        static let linuxKernel = MethodKey(stringValue: "linuxKernel")
        static let uefi = MethodKey(stringValue: "uefi")
        static let macOS = MethodKey(stringValue: "macOS")
        static let firmware = MethodKey(stringValue: "firmware")

        var stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: MethodKey.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: container.codingPath, debugDescription: "Expected one boot method.")
            )
        }
        switch key.stringValue {
        case MethodKey.linuxKernel.stringValue:
            self = .linuxKernel(try container.decode(LinuxKernelBoot.self, forKey: key))
        case MethodKey.uefi.stringValue:
            self = .uefi(try container.decode(UEFIBoot.self, forKey: key))
        case MethodKey.macOS.stringValue:
            self = .macOS(try container.decode(MacOSBoot.self, forKey: key))
        case MethodKey.firmware.stringValue:
            self = .firmware(try container.decode(FirmwareBoot.self, forKey: key))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: container,
                debugDescription: "\"\(key.stringValue)\" is not a supported boot method."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: MethodKey.self)
        switch self {
        case .linuxKernel(let boot):
            try container.encode(boot, forKey: .linuxKernel)
        case .uefi(let boot):
            try container.encode(boot, forKey: .uefi)
        case .macOS(let boot):
            try container.encode(boot, forKey: .macOS)
        case .firmware(let boot):
            try container.encode(boot, forKey: .firmware)
        }
    }
}

public struct LinuxKernelBoot: Codable, Hashable, Sendable {
    public var kernel: URL
    public var initialRamdisk: URL?
    public var commandLine: String

    public init(kernel: URL, initialRamdisk: URL? = nil, commandLine: String) {
        self.kernel = kernel
        self.initialRamdisk = initialRamdisk
        self.commandLine = commandLine
    }
}

public struct UEFIBoot: Codable, Hashable, Sendable {
    public var variableStore: URL
    // Made to match at each cold start; nil leaves the store as it is (ADR-0167).
    public var secureBoot: Bool?

    public init(variableStore: URL, secureBoot: Bool? = nil) {
        self.variableStore = variableStore
        self.secureBoot = secureBoot
    }
}

public struct MacOSBoot: Codable, Hashable, Sendable {
    public var hardwareModel: URL
    public var auxiliaryStorage: URL
    // Set only to install macOS: the worker installs from it into an empty machine and then stops.
    public var restoreImage: URL?
    // This run starts in macOS Recovery; a spec file may leave it out, which starts macOS (ADR-0237).
    public var startsInRecovery: Bool?

    public init(hardwareModel: URL, auxiliaryStorage: URL, restoreImage: URL? = nil, startsInRecovery: Bool? = nil) {
        self.hardwareModel = hardwareModel
        self.auxiliaryStorage = auxiliaryStorage
        self.restoreImage = restoreImage
        self.startsInRecovery = startsInRecovery
    }
}

// The account a macOS guest of macOS 27 or later creates on its first boot, which then logs in automatically.
// The set-up sets the locale through the guest agent; the framework's options take none (ADR-0125).
public struct GuestProvisioning: Codable, Hashable, Sendable {
    public var fullName: String
    public var user: String
    public var password: String
    public var enablesRemoteLogin: Bool
    public var locale: MacOSLocale?

    public init(
        fullName: String, user: String, password: String, enablesRemoteLogin: Bool = false, locale: MacOSLocale? = nil
    ) {
        self.fullName = fullName
        self.user = user
        self.password = password
        self.enablesRemoteLogin = enablesRemoteLogin
        self.locale = locale
    }

    // Virtualization refuses shorter passwords, and the user root.
    public static let minimumPasswordLength = 4

    public func validate() throws {
        guard password.count >= Self.minimumPasswordLength else {
            throw VirtualMachineSpecError.invalidProvisioning("the password is too short")
        }
        guard !password.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else {
            throw VirtualMachineSpecError.invalidProvisioning("the password has a line break")
        }
        guard user != "root" else { throw VirtualMachineSpecError.invalidProvisioning("the user cannot be root") }
        try GuestUserName.validate(user)
    }
}

// A disk; a disc goes in a `DiscDrive` (ADR-0152).
public struct DiskSpec: Codable, Hashable, Sendable {
    public var image: URL
    public var readOnly: Bool
    // Virtualization.framework's bus for a disk; nil is virtio. The engine puts every disk on NVMe (ADR-0147).
    public var bus: DiskBus?

    public init(image: URL, readOnly: Bool = false, bus: DiskBus? = nil) {
        self.image = image
        self.readOnly = readOnly
        self.bus = bus
    }
}

public enum NetworkAttachment: Codable, Hashable, Sendable {
    case nat(macAddress: MACAddress)
    case vmnet(network: NetworkSpec, ownership: NetworkOwnership, macAddress: MACAddress)

    public var macAddress: MACAddress {
        switch self {
        case .nat(let macAddress), .vmnet(_, _, let macAddress):
            macAddress
        }
    }
}

public enum NetworkOwnership: String, Codable, Sendable, CaseIterable {
    case daemon
    case worker
}

public enum VirtualMachineSpecError: Error, Equatable, Sendable {
    case emptyName
    case invalidCPUCount(Int)
    case insufficientMemory(UInt64)
    case invalidNetwork(NetworkSpecError)
    case invalidDisplay(DisplayError)
    case noBootDisk
    case invalidDiscDrives(DiscDriveError)
    case noDisplay
    case invalidProvisioning(String)
    case invalidConsoleInput(String)
    case invalidIdentifier(VirtualMachineID)
    case invalidClipboard(ClipboardError)
    case invalidShares(SharedFolderError)
    case invalidShortcuts(ShortcutProfileError)
    case invalidForwards(PortForwardError)
    case noSuspensionPlace
    case noProcessor
    case invalidProcessor(ProcessorModelError)
    case basicDisplayNotHere
    case basicDisplayWithoutDisplay
    case driversNotHere
    case driversOnBasicDisplay
    case invalidRosetta(RosettaError)
    case invalidAcceleratedGraphics(AcceleratedGraphicsError)
    case invalidSecurityKey(SecurityKeyError)
    case invalidNestedVirtualization(NestedVirtualizationError)
    case guestToolsDiscNotHere
    case nvmeNotHere
    case recoveryOnSetUp
    case recoveryFromSavedMemory
}

extension VirtualMachineSpecError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .emptyName:
            "The virtual machine needs a name."
        case .invalidCPUCount(let count):
            "\(count) is not a valid number of CPUs."
        case .insufficientMemory(let size):
            "\(size) bytes of memory is less than the minimum of \(VirtualMachineSpec.minimumMemorySize)."
        case .invalidNetwork(let error):
            error.description
        case .invalidDisplay(let error):
            error.description
        case .noBootDisk:
            "A machine that boots from a disk needs one."
        case .invalidDiscDrives(let error):
            error.description
        case .noDisplay:
            "A macOS machine needs a display."
        case .invalidProvisioning(let reason):
            "The guest account cannot be provisioned: \(reason)."
        case .invalidConsoleInput(let field):
            "The console input's \(field) is empty or holds a control character."
        case .invalidIdentifier(let id):
            "\(id) cannot be the machine's SMBIOS UUID: SMBIOS reads all zeros and all ones as none."
        case .invalidClipboard(let error):
            error.description
        case .invalidShares(let error):
            error.description
        case .invalidShortcuts(let error):
            error.description
        case .invalidForwards(let error):
            error.description
        case .noSuspensionPlace:
            "A machine resumes from a suspension only with a place for it."
        case .noProcessor:
            "A machine on the OSMates engine names its processor, with its maker, name, speed and MIDR_EL1, in its "
                + "configuration or in its spec file's firmware boot (ADR-0096)."
        case .invalidProcessor(let error):
            error.description
        case .basicDisplayNotHere:
            "Only a Windows machine on the OSMates engine starts on its basic display, without its virtio GPU."
        case .basicDisplayWithoutDisplay:
            "A machine without a display has no basic display to start on."
        case .driversNotHere:
            "Only a Windows machine on the OSMates engine installs the app's Windows drivers."
        case .driversOnBasicDisplay:
            "A start on the basic display installs no drivers."
        case .invalidRosetta(let error):
            error.description
        case .invalidAcceleratedGraphics(let error):
            error.description
        case .invalidSecurityKey(let error):
            error.description
        case .invalidNestedVirtualization(let error):
            error.description
        case .guestToolsDiscNotHere:
            "Only a machine on the OSMates engine, or Linux on Apple Virtualization, carries the guest tools' disc."
        case .nvmeNotHere:
            "Apple Virtualization's NVMe controller is for Linux machines only."
        case .recoveryOnSetUp:
            "Installing macOS and its set-up boot don't start in macOS Recovery."
        case .recoveryFromSavedMemory:
            "A start in macOS Recovery boots from the disk, so it resumes no saved memory."
        }
    }
}

extension NetworkAttachment: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case nat, vmnet
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .nat: .nat
        case .vmnet: .vmnet
        }
    }
}
