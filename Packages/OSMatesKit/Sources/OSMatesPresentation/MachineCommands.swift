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

    public init(engine: VirtualMachineEngineKind, system: GuestOperatingSystem?, origin: Origin? = nil) {
        self.engine = engine
        self.system = system
        self.origin = origin
    }

    // Snapshots belong to machines of the library, not to those started from a spec file.
    public var isLibraryMachine: Bool {
        if case .library = origin { true } else { false }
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
        system == .windows
    }

    // On Virtualization.framework a creation's runs are silent and have no settings to change (ADR-0144).
    public var hasSound: Bool {
        engine.takesSound(system) && !(engine == .virtualization && origin == .installation)
    }

    // There a spec file's machine takes its mute and microphone from the spec file, so its window only shows them
    // (ADR-0144 point 4).
    public var changesSound: Bool {
        hasSound && !(engine == .virtualization && origin == .specFile)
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
        SendKeys.groups(for: system, engine: engine)
    }

    // Keys of a PC keyboard that a Mac's lacks, in a submenu of their own.
    public var lackingKeys: [SendKeys] {
        SendKeys.lacking(for: system, engine: engine)
    }
}

// A full host volume leaves only Force Stop: the guest can neither resume nor shut down until there is room. A machine
// paused before its volume filled can still shut down on the room it kept (ADR-0073). A machine held while the Mac
// slept resumes and shuts down as the person's pause does; its snapshot and suspend stay the person's (ADR-0109).
public struct MachineCommands: Hashable, Sendable {
    public enum Primary: Hashable, Sendable {
        case start
        case pause
        case resume
    }

    public var primary: Primary
    public var canDoPrimary: Bool
    public var canShutDown: Bool
    // osmatesd stops and starts a library machine again, which applies an allowlist chosen while it ran (ADR-0086).
    public var canRestart: Bool
    // A running machine with a place for its memory, on an engine that saves it; one the person paused too (ADR-0064).
    public var canSuspend: Bool
    public var canForceStop: Bool
    public var canTakeSnapshot: Bool
    public var canSendKeys: Bool
    // The keyboard can be held for the guest.
    public var takesInput: Bool
    // An agent's lease: Take Control while it drives, Resume Agent while the person has the machine, End Agent Session
    // either way (ADR-0085).
    public var canTakeControl: Bool
    public var canResumeAgent: Bool
    public var canEndAgentSession: Bool
    // An agent drives the running machine: the window shows its pointer, and the person's input reaches nothing.
    public var agentDrives: Bool
    // Why a disc cannot go in or out now: nil while the run takes discs, or with a library machine shut down, which
    // osmatesd records for its next start (ADR-0152).
    public var discBlock: DiscNotNow?
    public var hasDiscDrive: Bool

    public var canChangeDisc: Bool {
        hasDiscDrive && discBlock == nil
    }

    public init(_ report: MachineReport, traits: MachineTraits) {
        let personPaused = report.state == .paused && report.pauseReason == .person
        let isAlive = report.state == .running || report.state == .paused || report.state == .stopping
        switch report.state {
        case .stopped, .failed, .suspended:
            primary = .start
            canDoPrimary = traits.canStartAgain
        case .paused:
            primary = .resume
            canDoPrimary = report.pauseReason?.personCanLift == true
        case .starting, .running, .stopping:
            primary = .pause
            canDoPrimary = report.state == .running
        }
        canShutDown =
            report.state == .running || (report.state == .paused && report.pauseReason?.letsTheGuestShutDown == true)
        canRestart = traits.isLibraryMachine && (report.state == .running || report.state == .paused)
        canSuspend = report.canSuspend && !report.isTakingSnapshot && (report.state == .running || personPaused)
        canForceStop = isAlive
        canTakeSnapshot = traits.isLibraryMachine && (report.state == .running || personPaused)
        canSendKeys = report.state == .running
        takesInput = report.state == .running
        // A suspended machine runs no agent until it resumes (ADR-0064).
        let isSuspended = report.state == .suspended
        canTakeControl = !isSuspended && report.control.map { !$0.isPaused } ?? false
        canResumeAgent = !isSuspended && report.control?.isPaused ?? false
        canEndAgentSession = report.control != nil
        agentDrives = canTakeControl && report.state == .running
        hasDiscDrive = !(report.discDrives ?? []).isEmpty
        discBlock = Self.discBlock(report, traits: traits)
    }

    private static func discBlock(_ report: MachineReport, traits: MachineTraits) -> DiscNotNow? {
        if report.isChangingDisc { return .changing }
        if traits.origin == .installation { return .creating }
        switch report.state {
        case .running: return report.takesDiscs ? nil : .atStart
        case .paused: return .paused
        case .starting: return .starting
        case .stopping: return .stopping
        case .suspended: return .suspended
        case .stopped, .failed:
            switch traits.origin {
            case .specFile: return .fromSpecFile
            case .library(isEphemeral: true): return .stopping
            default: return nil
            }
        }
    }
}
