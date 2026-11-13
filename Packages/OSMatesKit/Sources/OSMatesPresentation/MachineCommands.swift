import Foundation
import OSMatesApplication
import OSMatesDomain

// What a machine's window knows of the machine apart from its state (ADR-0048).
public struct MachineTraits: Hashable, Sendable {
    public enum Origin: Hashable, Sendable {
        // A throwaway clone is one osmatesd deletes once it stops.
        case library(isEphemeral: Bool)
        case specFile
        // A creation's install window, which offers no Start (ADR-0063).
        case installation
    }

    public var engine: VirtualMachineEngineKind
    public var system: GuestOperatingSystem?
    // From osmatesd, or for an installation from its assignment; nil until known.
    public var origin: Origin?
    // Its clipboard stays off and its network is never open; false until osmatesd says (ADR-0082 point 12).
    public var isAgentSandbox: Bool
    // Its spec has a sound device, which a Linux machine on Virtualization.framework has only with settings (ADR-0144).
    public var takesSound: Bool
    public var keyboard: SendKeys.Keyboard

    public init(
        engine: VirtualMachineEngineKind, system: GuestOperatingSystem?, origin: Origin? = nil,
        isAgentSandbox: Bool = false, takesSound: Bool? = nil, acceleratedGraphics: Bool = false
    ) {
        self.engine = engine
        self.system = system
        self.origin = origin
        self.isAgentSandbox = isAgentSandbox
        self.takesSound = takesSound ?? engine.takesSound(system)
        keyboard = SendKeys.Keyboard(engine: engine, acceleratedGraphics: acceleratedGraphics)
    }

    // Once it stopped, Start runs it again: osmatesd deletes a throwaway clone, and an unknown origin leaves open
    // which way to start it.
    public var canStartAgain: Bool {
        origin == .specFile || origin == .library(isEphemeral: false)
    }

    // One per system, so that customizing a Linux machine's toolbar leaves Windows machines' Clipboard item alone.
    public var toolbarIdentifier: String {
        "com.osmates.OSMates.machine.\(system?.rawValue ?? "unknown")"
    }

    // Windows and Linux machines choose how Command reaches them; macOS gets the Mac's keys as they are (ADR-0054).
    public var hasShortcutStyles: Bool {
        system != .macOS
    }

    public var hasClipboard: Bool {
        system.map(ClipboardSharing.sharesWithTheMac) == true
    }

    // On Virtualization.framework a creation's runs are silent and have no settings to change (ADR-0144).
    public var hasSound: Bool {
        takesSound && !(engine == .virtualization && origin == .installation)
    }

    // There a spec file's machine takes its mute and microphone from the spec file, so its window only shows them
    // (ADR-0144 point 4).
    public var changesSound: Bool {
        hasSound && !(engine == .virtualization && origin == .specFile)
    }

    // OSMates' own engine has a camera for Windows and Linux; a creation's runs have none on (ADR-0198).
    public var hasCamera: Bool {
        engine.takesCamera(system) && origin != .installation
    }

    // Start's Option alternate starts a Windows machine on the engine once without its virtio GPU (ADR-0114).
    public var hasBasicDisplayStart: Bool {
        engine == .hypervisor && system == .windows
    }

    // A library machine's start only: a spec file's says itself whether it has the GPU.
    public var canStartWithBasicDisplay: Bool {
        hasBasicDisplayStart && origin == .library(isEphemeral: false)
    }

    // The engine's Windows and Linux machines have the relative mouse; whether the window shows a display is the
    // window's (ADR-0113).
    public var capturesPointer: Bool {
        engine == .hypervisor && system != .macOS
    }

    public var sendKeys: [[SendKeys]] {
        SendKeys.groups(for: system, keyboard: keyboard)
    }

    // Keys of a PC keyboard that a Mac's lacks, in a submenu of their own.
    public var lackingKeys: [SendKeys] {
        SendKeys.lacking(for: system, keyboard: keyboard)
    }
}

// The window's toolbar, menus and Dock menu, from the engine's rules (ADR-0048).
public struct MachineCommands: Hashable, Sendable {
    public enum Primary: Hashable, Sendable {
        // Also a suspended machine's, which resumes from its saved memory (ADR-0064).
        case start
        case pause
        case resume
    }

    public let actions: MachineActions
    public var primary: Primary
    public var canDoPrimary: Bool
    public var canShutDown: Bool
    public var canRestart: Bool
    public var canSuspend: Bool
    public var canForceStop: Bool
    public var canTakeSnapshot: Bool
    public var canSendKeys: Bool
    // The keyboard can be held for the guest.
    public var takesInput: Bool
    public var canTakeControl: Bool
    public var canResumeAgent: Bool
    public var canEndAgentSession: Bool
    // An agent drives the running machine: the window shows its pointer, and the person's input reaches nothing.
    public var agentDrives: Bool
    public var discBlock: DiscNotNow?
    public var hasDiscDrive: Bool

    public var canChangeDisc: Bool {
        hasDiscDrive && discBlock == nil
    }

    // `isStarting`: a start from the window waits for the machine to run in a new worker.
    public init(_ report: MachineReport, traits: MachineTraits, isStarting: Bool = false) {
        self.init(MachineCondition(report, traits: traits, isStarting: isStarting))
    }

    // The window's condition, with what the window itself knows: its start, its disc change and the disc osmatesd
    // recorded since the run ended.
    public init(_ condition: MachineCondition) {
        let actions = MachineActions(condition)
        self.actions = actions
        let action = actions.resolve(.primary)
        primary =
            switch action {
            case .pause: .pause
            case .resume where condition.phase == .paused: .resume
            default: .start
            }
        canDoPrimary = actions.allows(action)
        canShutDown = actions.allows(.shutDown)
        canRestart = actions.allows(.restart)
        canSuspend = actions.allows(.suspend)
        canForceStop = actions.allows(.forceStop)
        // The window's sheet reads the engine's snapshotMemory: a stopped machine's snapshot saves its disks only.
        canTakeSnapshot = actions.allows(.takeSnapshot)
        canSendKeys = condition.phase == .running
        takesInput = condition.phase == .running
        canTakeControl = actions.allows(.takeControl)
        canResumeAgent = actions.allows(.resumeAgent)
        canEndAgentSession = actions.allows(.endAgentSession)
        agentDrives = canTakeControl && condition.phase == .running
        hasDiscDrive = condition.hasDiscDrive
        discBlock = actions.discBlock
    }
}
