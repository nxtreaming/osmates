import Foundation
import OSMatesDomain

// Everything a person does to one machine from the library, the menus, the menu bar extra or the machine's window.
public enum MachineAction: String, Hashable, Sendable, CaseIterable {
    case start, startWithBasicDisplay
    // A shut-down macOS machine, once in macOS Recovery (ADR-0237).
    case startInRecovery
    // A suspended machine from its saved memory, or a pause the person may lift.
    case resume
    case pause, suspend, shutDown, forceStop, restart, cancelStart
    case showWindow, openTerminal, openVSCode
    case takeControl, resumeAgent, endAgentSession, undoAgentSession
    case takeSnapshot, showSnapshots, openSettings
    // After a question; each part goes back on by hand (ADR-0243).
    case isolate
    // A running library macOS machine saved, then updated by Software Update (ADR-0133).
    case updateMacOS
    case insertDisc, ejectDisc, compactDisk
    // A shut-down machine's disk into a file of the person's, from the app's Machine menu (ADR-0147 point 8).
    case exportDisk
    // A shut-down library machine to the library on another volume, and its bundle in Finder (ADR-0159).
    case moveToVolume, showInFinder
    // A new name, edited in place in the library's sidebar (ADR-0235).
    case rename
    case stopCreating, resumeCreation, delete
    case showActivity, showRecordings, showInLibrary
    // The person's own agent in the app's Agent window for the machine (ADR-0200).
    case askAgent
    // A shut-down machine becomes a template, a template a machine again, and the creator makes a machine from one
    // (ADR-0161).
    case makeTemplate, removeTemplate, newFromTemplate
}

// Why an action is off now, which a help tag or a disabled item's reason words.
public enum MachineActionRefusal: Hashable, Sendable {
    case phase(MachineCondition.Phase)
    // Not for this kind of machine; nil while osmatesd has not said which kind it is.
    case origin(MachineCondition.Origin?)
    case noWorker
    // A hold the person cannot lift, or one that keeps the snapshot and the suspend the person's (ADR-0073, ADR-0109).
    case heldByHost(PauseReason)
    case compacting
    case exporting
    case moving
    case starting
    case snapshotPending
    case cannotSuspendNow
    case noAgent
    case agentPaused
    case agentDriving
    case noSessionSnapshot
    case noDisplay
    case notWindowsOnTheEngine
    case disc(DiscNotNow)
    case noDiscDrive
    case noDisc
    case notMacOS
}

// The one rule for each action, from the machine's condition (ADR-0047, ADR-0048, ADR-0111).
public struct MachineActions: Hashable, Sendable {
    public struct Item: Hashable, Sendable, Identifiable {
        public var action: MachineAction
        public var refusal: MachineActionRefusal?
        // Start's Option alternate in the menus: Start with Basic Display (ADR-0114) or Start in Recovery (ADR-0237).
        public var alternates: [Item]

        public var id: MachineAction { action }
        public var isEnabled: Bool { refusal == nil }
    }

    // Whether Take Snapshot can save memory, and starts with it on: a running machine has it, and a suspended one keeps
    // it (ADR-0064).
    public struct SnapshotMemory: Hashable, Sendable {
        public var canInclude: Bool
        public var includesByDefault: Bool
    }

    public let condition: MachineCondition

    public init(_ condition: MachineCondition) {
        self.condition = condition
    }

    public static func available(_ condition: MachineCondition) -> [Item] {
        MachineActions(condition).all.filter(\.isEnabled)
    }

    public var all: [Item] {
        MachineAction.allCases.map(item)
    }

    public func allows(_ action: MachineAction) -> Bool {
        refusal(of: action) == nil
    }

    public func item(_ action: MachineAction) -> Item {
        Item(action: action, refusal: refusal(of: action), alternates: [])
    }

    // What a surface shows, in its order and groups: an action it hides while off is left out, and a group left empty
    // goes.
    public func items(in placement: ActionPlacement) -> [[Item]] {
        placement.groups.map { group in
            group.compactMap { slot -> Item? in
                let action = resolve(slot.choice)
                var item = self.item(action)
                guard item.isEnabled || !slot.hidesWhenOff else { return nil }
                if placement.hasStartAlternate, action == .start || action == .resume, let alternate = startAlternate {
                    let alternate = self.item(alternate)
                    item.alternates = alternate.isEnabled || !slot.hidesWhenOff ? [alternate] : []
                }
                return item
            }
        }
        .filter { !$0.isEmpty }
    }

    public func resolve(_ choice: ActionPlacement.Choice) -> MachineAction {
        switch choice {
        case .action(let action):
            return action
        case .startOrResume:
            return condition.phase == .suspended || condition.phase == .paused ? .resume : .start
        case .primary:
            switch condition.phase {
            case .stopped, .failed, .waitingToStart, .creating, .creationInterrupted, .offline: return .start
            case .suspended, .paused: return .resume
            case .starting, .running, .stopping: return .pause
            }
        case .lifecycle:
            if allows(.shutDown) { return .shutDown }
            if condition.hostHold != nil, allows(.forceStop) { return .forceStop }
            return resolve(.startOrResume)
        case .window:
            let reachedBySSH = condition.origin == .library || condition.origin == .temporary
            return !condition.hasDisplay && reachedBySSH ? .openTerminal : .showWindow
        case .control:
            return condition.agent?.isPaused == true ? .resumeAgent : .takeControl
        case .template:
            return condition.origin == .template ? .removeTemplate : .makeTemplate
        }
    }

    // A Windows machine on the engine starts on its basic display (ADR-0114), and a macOS machine in macOS Recovery
    // (ADR-0237).
    private var startAlternate: MachineAction? {
        if offersBasicDisplay { return .startWithBasicDisplay }
        return condition.system == .macOS ? .startInRecovery : nil
    }

    private var offersBasicDisplay: Bool {
        condition.system == .windows && condition.engine == .hypervisor
    }

    public var snapshotMemory: SnapshotMemory {
        let hasMemory = condition.phase == .running || condition.isPausedByThePerson || condition.phase == .suspended
        return SnapshotMemory(canInclude: hasMemory, includesByDefault: hasMemory)
    }

    // A failure's recovery actions, as buttons beside it (ADR-0104).
    public var offersRecovery: Bool {
        isKeptByTheLibrary && !condition.phase.isCreation && !condition.isCompacting
    }

    // The clipboard's choices take effect while the guest runs or is paused.
    public var canChooseClipboard: Bool {
        condition.phase == .running || condition.phase == .paused
    }

    // Why drive 1's disc cannot go in or out now: nil while the run takes discs, or with a library machine shut down,
    // which osmatesd records for its next start (ADR-0152).
    public var discBlock: DiscNotNow? {
        if condition.isChangingDisc { return .changing }
        if condition.origin == .installation { return .creating }
        switch condition.phase {
        case .creating, .creationInterrupted: return .creating
        case .running: return condition.takesDiscsWhileRunning == false ? .atStart : nil
        case .paused: return .paused
        case .waitingToStart, .starting: return .starting
        case .stopping: return .stopping
        case .suspended: return .suspended
        // Every action waits for its volume (ADR-0159).
        case .offline: return nil
        case .stopped, .failed:
            switch condition.origin {
            case .specFile: return .fromSpecFile
            // osmatesd deleted the one its window shows.
            case .temporary: return condition.isListed ? nil : .stopping
            default: return nil
            }
        }
    }

    // MARK: - The rules

    public func refusal(of action: MachineAction) -> MachineActionRefusal? {
        // Nothing of a machine whose volume is not attached runs or changes until it is back (ADR-0159).
        if condition.phase == .offline, action != .showActivity, action != .showRecordings {
            return .phase(.offline)
        }
        return switch action {
        case .start: startRefusal
        case .startWithBasicDisplay: basicDisplayRefusal
        case .startInRecovery: recoveryRefusal
        case .resume: resumeRefusal
        case .pause: first(phase(is: .running), worker)
        case .suspend: suspendRefusal
        case .shutDown: shutDownRefusal
        case .forceStop: first(phase(in: [.running, .paused, .stopping]), worker)
        case .restart: first(phase(in: [.running, .paused]), origin(in: [.library]))
        case .cancelStart: phase(is: .waitingToStart)
        case .showWindow: first(phase(in: [.running, .paused, .stopping]), worker, display)
        case .openTerminal, .openVSCode: first(phase(is: .running), origin(in: [.library, .temporary]), worker)
        case .takeControl: controlRefusal(paused: false)
        case .resumeAgent: controlRefusal(paused: true)
        case .endAgentSession: condition.agent == nil ? .noAgent : nil
        case .undoAgentSession: condition.canUndoAgentSession ? nil : .noSessionSnapshot
        case .takeSnapshot: snapshotRefusal
        case .showSnapshots: origin(in: [.library, .temporary, .template])
        case .openSettings: origin(in: [.library, .temporary])
        case .isolate: origin(in: [.library, .temporary])
        case .updateMacOS:
            first(
                origin(in: [.library]), condition.system == .macOS ? nil : .notMacOS, phase(is: .running), worker)
        case .insertDisc: first(drive, unchanging, discBlock.map(MachineActionRefusal.disc))
        case .ejectDisc:
            first(drive, unchanging, discBlock.map(MachineActionRefusal.disc), condition.hasDisc ? nil : .noDisc)
        case .compactDisk:
            first(
                off, origin(in: [.library, .temporary]), condition.isCompacting ? .compacting : nil,
                condition.isMoving ? .moving : nil)
        case .exportDisk: exportRefusal
        case .moveToVolume:
            first(phase(in: [.stopped, .failed]), origin(in: [.library]), busy)
        case .showInFinder: origin(in: [.library, .temporary])
        // A creation has no name to change until it is a machine.
        case .rename:
            first(
                condition.phase.isCreation ? .origin(.installation) : nil,
                origin(in: [.library, .temporary, .template]))
        case .stopCreating: stopCreatingRefusal
        case .resumeCreation: phase(is: .creationInterrupted)
        case .delete: deleteRefusal
        case .showActivity, .showRecordings:
            condition.phase.isCreation || condition.origin == .installation ? .origin(.installation) : nil
        // A template never runs, and a creation is no machine yet.
        case .askAgent:
            first(condition.phase.isCreation ? .origin(.installation) : nil, origin(in: [.library, .temporary]))
        case .showInLibrary: showInLibraryRefusal
        case .makeTemplate:
            first(phase(in: [.stopped, .failed]), origin(in: [.library]), startable)
        case .removeTemplate: first(origin(in: [.template]), startable)
        case .newFromTemplate: first(origin(in: [.template]), condition.isCompacting ? .compacting : nil)
        }
    }

    // Library and spec-file machines start again. A temporary machine starts while the library lists it, before its
    // first run or kept with its workspace (ADR-0082 point 11); osmatesd deleted the one a stopped window shows.
    private var startRefusal: MachineActionRefusal? {
        let origins: [MachineCondition.Origin] =
            condition.isListed ? [.library, .temporary, .specFile] : [.library, .specFile]
        return first(phase(in: [.stopped, .failed]), origin(in: origins), startable)
    }

    // A spec file says itself whether its machine has the GPU (ADR-0114).
    private var basicDisplayRefusal: MachineActionRefusal? {
        first(
            startRefusal, offersBasicDisplay ? nil : .notWindowsOnTheEngine, origin(in: [.library, .temporary]),
            display)
    }

    // A shut-down library or temporary macOS machine; a spec file says itself where its machine starts (ADR-0237).
    private var recoveryRefusal: MachineActionRefusal? {
        first(startRefusal, condition.system == .macOS ? nil : .notMacOS, origin(in: [.library, .temporary]))
    }

    private var resumeRefusal: MachineActionRefusal? {
        switch condition.phase {
        case .suspended:
            first(origin(in: [.library, .specFile]), startable)
        case .paused:
            first(worker, condition.personCanLiftPause ? nil : hold)
        default:
            .phase(condition.phase)
        }
    }

    // A machine the person paused suspends too; a machine the host holds does not (ADR-0064, ADR-0109).
    private var suspendRefusal: MachineActionRefusal? {
        let state = condition.phase == .paused ? (condition.isPausedByThePerson ? nil : hold) : phase(is: .running)
        let kind: MachineActionRefusal? =
            switch condition.origin {
            case .library: nil
            case .specFile, nil: condition.suspendKeepsWindow ? nil : .origin(condition.origin)
            case .temporary, .installation, .template: .origin(condition.origin)
            }
        return first(
            state, kind, worker, condition.canSuspendNow ? nil : .cannotSuspendNow,
            condition.isSnapshotPending ? .snapshotPending : nil)
    }

    // A guest the host holds at a write it cannot make cannot answer: Force Stop asks instead (ADR-0073).
    private var shutDownRefusal: MachineActionRefusal? {
        let state: MachineActionRefusal? =
            switch condition.phase {
            case .running: nil
            case .paused: condition.pauseReason?.letsTheGuestShutDown == true ? nil : hold
            default: .phase(condition.phase)
            }
        return first(state, worker)
    }

    // A suspended machine runs no agent until it resumes (ADR-0064).
    private func controlRefusal(paused: Bool) -> MachineActionRefusal? {
        guard let agent = condition.agent else { return .noAgent }
        if condition.phase == .suspended { return .phase(.suspended) }
        if agent.isPaused != paused { return paused ? .agentDriving : .agentPaused }
        return nil
    }

    // One rule for the library, the Snapshots view and the window: never a temporary machine, nor one the host holds.
    private var snapshotRefusal: MachineActionRefusal? {
        let state: MachineActionRefusal? =
            switch condition.phase {
            case .running, .stopped, .failed, .suspended: nil
            case .paused: condition.isPausedByThePerson ? nil : hold
            default: .phase(condition.phase)
            }
        return first(origin(in: [.library]), state, condition.isSnapshotPending ? .snapshotPending : nil)
    }

    // A disk is exported from a shut-down machine, not a suspended one (ADR-0147 point 8).
    private var exportRefusal: MachineActionRefusal? {
        first(phase(in: [.stopped, .failed]), origin(in: [.library, .temporary]), busy)
    }

    // A compaction, an export or a move holds the machine's files.
    private var busy: MachineActionRefusal? {
        first(
            condition.isCompacting ? .compacting : nil, condition.isExporting ? .exporting : nil,
            condition.isMoving ? .moving : nil)
    }

    // A creation whose worker ends is cancelled already (ADR-0063).
    private var stopCreatingRefusal: MachineActionRefusal? {
        if case .creating(let step) = condition.phase, step != .stopping { return nil }
        return .phase(condition.phase)
    }

    private var deleteRefusal: MachineActionRefusal? {
        if condition.phase == .creationInterrupted { return nil }
        return first(
            off, origin(in: [.library, .temporary, .template]), condition.isCompacting ? .compacting : nil,
            condition.isMoving ? .moving : nil)
    }

    // The library lists a spec-file machine only while it runs.
    private var showInLibraryRefusal: MachineActionRefusal? {
        switch condition.origin {
        case .library, .temporary, .installation, .template: nil
        case .specFile: condition.phase.isUnderway ? nil : .phase(condition.phase)
        case nil: .origin(nil)
        }
    }

    // MARK: - Parts of the rules

    private var isKeptByTheLibrary: Bool {
        condition.origin == .library || condition.origin == .temporary
    }

    // A template's disc stays as it was made (ADR-0161).
    private var unchanging: MachineActionRefusal? {
        condition.origin == .template ? .origin(.template) : nil
    }

    private var off: MachineActionRefusal? {
        condition.phase.isOff ? nil : .phase(condition.phase)
    }

    private var startable: MachineActionRefusal? {
        first(
            condition.isCompacting ? .compacting : nil, condition.isMoving ? .moving : nil,
            condition.isStartInFlight ? .starting : nil)
    }

    private var worker: MachineActionRefusal? {
        condition.hasWorker ? nil : .noWorker
    }

    private var display: MachineActionRefusal? {
        condition.hasDisplay ? nil : .noDisplay
    }

    private var drive: MachineActionRefusal? {
        condition.hasDiscDrive ? nil : .noDiscDrive
    }

    private var hold: MachineActionRefusal {
        condition.pauseReason.map(MachineActionRefusal.heldByHost) ?? .phase(condition.phase)
    }

    private func phase(is phase: MachineCondition.Phase) -> MachineActionRefusal? {
        condition.phase == phase ? nil : .phase(condition.phase)
    }

    private func phase(in phases: [MachineCondition.Phase]) -> MachineActionRefusal? {
        phases.contains(condition.phase) ? nil : .phase(condition.phase)
    }

    private func origin(in origins: [MachineCondition.Origin]) -> MachineActionRefusal? {
        condition.origin.map { origins.contains($0) } == true ? nil : .origin(condition.origin)
    }

    private func first(_ refusals: MachineActionRefusal?...) -> MachineActionRefusal? {
        refusals.lazy.compactMap { $0 }.first
    }
}

// The surfaces that show a machine's actions, each with its order, its groups between separators and whether it hides
// an action that is off or shows it disabled: menus and toolbars disable, the context menu and the menu bar extra hide.
public enum ActionPlacement: String, Hashable, Sendable, CaseIterable {
    case libraryToolbar, libraryContextMenu, machineMenu, menuBarExtra
    case machineWindowToolbar, machineWindowMenu, dockMenu
    case overview, stoppedPage

    // One place in a surface, which may name one action of two by the machine's state.
    public enum Choice: Hashable, Sendable {
        case action(MachineAction)
        // Start, or Resume for a suspended or paused machine.
        case startOrResume
        // The window's one button: Start, Pause or Resume.
        case primary
        // The library toolbar's: Shut Down, Force Stop for a machine the host holds, else Start or Resume.
        case lifecycle
        // A toolbar's Show Window, or Open in Terminal in its place for a headless library machine (ADR-0056).
        case window
        // Take Control, or Resume Agent while the agent's lease is paused (ADR-0085).
        case control
        // Make Template, or Turn Back into Machine for a template (ADR-0161).
        case template
    }

    public struct Slot: Hashable, Sendable {
        public var choice: Choice
        public var hidesWhenOff: Bool
    }

    public var groups: [[Slot]] {
        switch self {
        case .libraryToolbar:
            [shown(.lifecycle, .window) + hidden(.control) + shown(.action(.openSettings))]
        case .libraryContextMenu:
            [
                hidden(
                    .startOrResume, .action(.pause), .action(.suspend), .action(.shutDown), .action(.restart),
                    .action(.forceStop), .action(.cancelStart)),
                hidden(.action(.showWindow), .action(.openTerminal), .action(.openVSCode)),
                hidden(.control, .action(.endAgentSession)),
                hidden(.action(.takeSnapshot), .action(.updateMacOS), .action(.openSettings)),
                hidden(.action(.rename), .action(.showInFinder), .action(.moveToVolume)),
                hidden(.action(.newFromTemplate), .template),
                hidden(.action(.stopCreating), .action(.resumeCreation)), hidden(.action(.delete)),
            ]
        case .machineMenu:
            [
                shown(
                    .startOrResume, .action(.pause), .action(.suspend), .action(.shutDown), .action(.restart),
                    .action(.forceStop)),
                shown(.action(.showWindow), .action(.openTerminal), .action(.openVSCode)),
                shown(.control, .action(.endAgentSession), .action(.undoAgentSession)),
                shown(
                    .action(.takeSnapshot), .action(.updateMacOS), .action(.insertDisc), .action(.ejectDisc),
                    .action(.compactDisk), .action(.exportDisk)),
                shown(.template, .action(.newFromTemplate)),
                shown(
                    .action(.openSettings), .action(.isolate), .action(.showActivity), .action(.showRecordings),
                    .action(.askAgent)),
                shown(.action(.rename), .action(.showInFinder), .action(.moveToVolume)),
                shown(.action(.delete)),
            ]
        case .menuBarExtra:
            [
                hidden(.action(.showWindow), .action(.openTerminal)),
                hidden(
                    .control, .action(.endAgentSession), .action(.pause), .action(.resume), .action(.suspend),
                    .action(.cancelStart), .action(.shutDown)),
            ]
        case .machineWindowToolbar:
            [shown(.primary, .action(.shutDown), .action(.takeSnapshot), .action(.forceStop), .action(.restart))]
        // Discs are the window's I/O menu's, beside the person's input.
        case .machineWindowMenu:
            [
                shown(.primary, .action(.suspend), .action(.shutDown), .action(.restart), .action(.forceStop)),
                shown(.action(.takeSnapshot), .action(.showSnapshots)),
                shown(.action(.openSettings), .action(.isolate)),
                shown(.action(.showInLibrary), .action(.showActivity), .action(.showRecordings), .action(.askAgent)),
                shown(
                    .action(.takeControl), .action(.resumeAgent), .action(.endAgentSession),
                    .action(.undoAgentSession)),
            ]
        case .dockMenu:
            [shown(.primary, .action(.suspend), .action(.shutDown), .action(.takeSnapshot))]
        case .overview:
            [
                hidden(.action(.cancelStart)),
                hidden(.control, .action(.endAgentSession), .action(.undoAgentSession), .action(.showActivity)),
                shown(.action(.openTerminal), .action(.openVSCode)), hidden(.action(.compactDisk)),
                shown(.action(.insertDisc), .action(.ejectDisc)),
                hidden(.action(.newFromTemplate), .action(.removeTemplate)),
                hidden(.action(.stopCreating), .action(.resumeCreation), .action(.delete)),
            ]
        case .stoppedPage:
            [hidden(.startOrResume, .action(.cancelStart))]
        }
    }

    // Start's Option alternate is in the app's and the window's Machine menus and the library's context menu (ADR-0114,
    // ADR-0237).
    public var hasStartAlternate: Bool {
        self == .machineMenu || self == .machineWindowMenu || self == .libraryContextMenu
    }

    private func shown(_ choices: Choice...) -> [Slot] {
        choices.map { Slot(choice: $0, hidesWhenOff: false) }
    }

    private func hidden(_ choices: Choice...) -> [Slot] {
        choices.map { Slot(choice: $0, hidesWhenOff: true) }
    }
}
