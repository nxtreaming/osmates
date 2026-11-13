import Foundation
import OSMatesDomain
import OSMatesPresentation

// What the App Intents say back, which Siri may read aloud, so no guest's words are in it (ADR-0180).
public enum ShortcutWords {
    public static func system(of machine: LibraryEntry) -> String {
        LibraryWords.system(machine.system)
    }

    public static func state(of machine: LibraryEntry) -> String {
        LibraryWords.status(of: machine)
    }

    public static func subtitle(of machine: LibraryEntry) -> String {
        String(
            localized: "\(system(of: machine)), \(state(of: machine))", bundle: .module,
            comment: "A machine in Shortcuts: its system and its state, as Windows, Running")
    }

    public static func symbolName(of machine: LibraryEntry) -> String {
        LibraryWords.symbolName(of: machine)
    }

    public static func outcome(_ done: MachineShortcuts.Done) -> String {
        let name = done.machine.name
        return switch done.outcome {
        case .started: String(localized: "“\(name)” is running.", bundle: .module)
        case .resumed: String(localized: "“\(name)” continued where it was suspended.", bundle: .module)
        case .agentAnswers: String(localized: "“\(name)” is running, and its guest agent answers.", bundle: .module)
        case .alreadyRunning: String(localized: "“\(name)” is already running.", bundle: .module)
        case .paused: String(localized: "“\(name)” is paused.", bundle: .module)
        case .shuttingDown: String(localized: "“\(name)” is shutting down.", bundle: .module)
        case .shutDown: String(localized: "“\(name)” is shut down.", bundle: .module)
        case .stillShuttingDown(let wait): stillShuttingDown(name, wait)
        case .forcedOff: String(localized: "“\(name)” was turned off.", bundle: .module)
        case .startCancelled: String(localized: "“\(name)” no longer waits to start.", bundle: .module)
        case .notRunning: String(localized: "“\(name)” isn’t running.", bundle: .module)
        case .keepsItsMemory: String(localized: "“\(name)” is suspended. Its memory stays saved.", bundle: .module)
        case .suspended: String(localized: "“\(name)” is suspended, with its memory saved.", bundle: .module)
        case .alreadySuspended: String(localized: "“\(name)” is already suspended.", bundle: .module)
        case .snapshot(let record) where record.includesMemory:
            String(localized: "Took “\(record.name)” of “\(name)”, with its memory.", bundle: .module)
        case .snapshot(let record):
            String(localized: "Took “\(record.name)” of “\(name)”, with its disks only.", bundle: .module)
        }
    }

    private static func stillShuttingDown(_ name: String, _ wait: ShutdownWait?) -> String {
        switch (wait?.work, wait?.percent) {
        case (.installingUpdates?, let percent?):
            String(
                localized: "“\(name)” is still shutting down. Windows is installing updates, \(Self.percent(percent)).",
                bundle: .module)
        case (.installingUpdates?, nil):
            String(localized: "“\(name)” is still shutting down. Windows is installing updates.", bundle: .module)
        default: String(localized: "“\(name)” is still shutting down.", bundle: .module)
        }
    }

    private static func percent(_ value: Int) -> String {
        Formats.percent(Double(value) / 100)
    }

    public static func failure(_ failure: ShortcutFailure) -> String {
        switch failure {
        case .refused(let action, let refusal, let machine): refused(action, refusal, machine)
        case .explained(let explanation, _): text(of: explanation)
        case .notInLibrary: String(localized: "The machine isn’t in your OSMates library anymore.", bundle: .module)
        }
    }

    // OSMates' surfaces mark a guest's words; a voice can't, so they are left out.
    public static func text(of explanation: Explanation) -> String {
        explanation.text.rendered { _ in leftOut }
    }

    static var leftOut: String {
        String(localized: "(what the guest said is left out)", bundle: .module)
    }

    // The library's question, read as one dialog.
    public static func forceStopQuestion(_ machine: LibraryEntry, _ warning: StopPolicy.ForceStopWarning) -> String {
        let words = ConfirmationWords.forceStop(machine: machine.name, warning: warning)
        return "\(words.title) \(words.message)"
    }

    private static func refused(_ action: MachineAction, _ refusal: MachineActionRefusal, _ machine: LibraryEntry)
        -> String
    {
        let name = machine.name
        return switch refusal {
        case .phase(.offline): OverviewWords.offline(machine.volume)
        case .phase(.starting), .phase(.waitingToStart), .starting:
            String(localized: "“\(name)” is still starting. Run the shortcut again once it runs.", bundle: .module)
        case .phase(.stopping): String(localized: "“\(name)” is shutting down.", bundle: .module)
        case .phase(.stopped), .phase(.failed), .phase(.suspended):
            String(localized: "“\(name)” isn’t running.", bundle: .module)
        case .phase(.paused): String(localized: "“\(name)” is paused.", bundle: .module)
        case .phase(.running): String(localized: "“\(name)” is running.", bundle: .module)
        case .phase(.creating), .phase(.creationInterrupted):
            String(localized: "“\(name)” is being created.", bundle: .module)
        case .heldByHost(let reason):
            String(localized: "“\(name)” is paused because \(reason.cause).", bundle: .module)
        case .origin(.template):
            String(
                localized: "“\(name)” is a template, which never starts or changes. Turn it back into a machine first.",
                bundle: .module)
        case .origin(.temporary): temporary(action, name)
        case .origin: String(localized: "“\(name)” isn’t a machine of your library.", bundle: .module)
        case .noWorker: String(localized: "“\(name)” isn’t ready yet. Try again in a moment.", bundle: .module)
        case .compacting:
            String(localized: "The disk of “\(name)” is being compacted. Try again once it’s done.", bundle: .module)
        case .exporting:
            String(localized: "A disk of “\(name)” is being exported. Try again once it’s done.", bundle: .module)
        case .moving: String(localized: "“\(name)” is moving to another volume.", bundle: .module)
        case .snapshotPending:
            String(localized: "“\(name)” is taking a snapshot. Try again once it’s done.", bundle: .module)
        case .cannotSuspendNow:
            String(localized: "“\(name)” can’t be suspended now. Shut it down instead.", bundle: .module)
        default: String(localized: "“\(name)” can’t do that now.", bundle: .module)
        }
    }

    private static func temporary(_ action: MachineAction, _ name: String) -> String {
        switch action {
        case .suspend: String(localized: "“\(name)” is temporary, so it can’t be suspended.", bundle: .module)
        case .takeSnapshot: String(localized: "“\(name)” is temporary, so it keeps no snapshots.", bundle: .module)
        default: String(localized: "“\(name)” is temporary.", bundle: .module)
        }
    }
}

// Find Machines' System filter: one case per word the library shows.
public enum ShortcutSystem: String, CaseIterable, Sendable {
    case linux, macOS, windows, freeBSD, unknown

    public init(_ machine: LibraryEntry) {
        self =
            switch machine.system {
            case .linux: .linux
            case .macOS: .macOS
            case .windows: .windows
            case .freeBSD: .freeBSD
            case nil: .unknown
            }
    }

    public var title: String {
        switch self {
        case .linux: LibraryWords.system(.linux)
        case .macOS: LibraryWords.system(.macOS)
        case .windows: LibraryWords.system(.windows)
        case .freeBSD: LibraryWords.system(.freeBSD)
        case .unknown: LibraryWords.system(nil)
        }
    }
}

// Find Machines' State filter: the phases of a library machine, in the library's words.
public enum ShortcutState: String, CaseIterable, Sendable {
    case waitingToStart, starting, running, paused, shuttingDown, stopped, failed, suspended, offline

    // Nil for a creation, whose state is its step; the query lists none.
    public init?(_ machine: LibraryEntry) {
        switch machine.condition.phase {
        case .waitingToStart: self = .waitingToStart
        case .starting: self = .starting
        case .running: self = .running
        case .paused: self = .paused
        case .stopping: self = .shuttingDown
        case .stopped: self = .stopped
        case .failed: self = .failed
        case .suspended: self = .suspended
        case .offline: self = .offline
        case .creating, .creationInterrupted: return nil
        }
    }

    public var title: String {
        let phase: MachineCondition.Phase =
            switch self {
            case .waitingToStart: .waitingToStart
            case .starting: .starting
            case .running: .running
            case .paused: .paused
            case .shuttingDown: .stopping
            case .stopped: .stopped
            case .failed: .failed
            case .suspended: .suspended
            case .offline: .offline
            }
        return MachineStatus.Phase(phase).title()
    }
}
