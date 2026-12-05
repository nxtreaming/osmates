import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// Every gate the library's entry and the machine's window had, answered by one engine for both. A gate keeps its old
// answer, unless one of the design's decisions changed it; that row names the decision (ADR-0047, ADR-0048, ADR-0111).
@Suite struct MachineActionsParityTests {
    // Where the library and the window disagreed, or a surface lacked an action, and what each now says.
    enum Decision: String, CaseIterable, Sendable {
        case restartIsForLibraryMachines = "Restart is for persistent library machines only"
        case forceStopWhileItRuns = "Force Stop while running, paused or stopping, never starting"
        case shutDownOfAHeldMachine = "No Shut Down where shutting down cuts power; Force Stop asks"
        case takeSnapshotOneRule = "Take Snapshot: running, paused by the person, stopped, failed or suspended"
        case suspendedResumes = "A suspended machine resumes"
        case basicDisplayHasADisplay = "Basic Display needs a display"
        case agentHistoryOfAnyMachine = "Agent Activity and Recordings of any machine but a creation"
        case temporaryIsDeleted = "A temporary machine is deleted when it stops: it does not suspend"
    }

    struct Gate: Sendable, CustomTestStringConvertible {
        var label: String
        var machine: MachineScenario
        var action: MachineAction
        // Nil where that surface does not know the machine, or has no such action.
        var library: Bool?
        var window: Bool?
        var decision: Decision?

        var testDescription: String { label }

        init(
            _ label: String, _ machine: MachineScenario, _ action: MachineAction, library: Bool?, window: Bool?,
            _ decision: Decision? = nil
        ) {
            self.label = label
            self.machine = machine
            self.action = action
            self.library = library
            self.window = window
            self.decision = decision
        }
    }

    typealias M = MachineScenario
    static let temporary = MachineTraits.Origin.library(isEphemeral: true)
    static let full = PauseReason.volumeFull(path: "/m/disk.img")
    static let low = PauseReason.volumeLow(path: "/m/disk.img", resumesAt: 6 << 30)
    static let tpm = PauseReason.tpmStateUnsaved(path: "/m/tpm", reason: "Permission denied")
    static let disc = URL(filePath: "/Users/ana/osmdisc1.iso")

    static let lifecycle: [Gate] = [
        Gate("a stopped machine starts", M(state: .stopped), .start, library: true, window: true),
        Gate("a failed machine starts", M(state: .failed), .start, library: true, window: true),
        Gate(
            "a suspended machine does not start", M(state: .suspended), .start, library: false, window: false,
            .suspendedResumes),
        Gate(
            "a suspended machine resumes", M(state: .suspended), .resume, library: true, window: true,
            .suspendedResumes),
        Gate(
            "a new temporary machine the library lists starts", M(state: .stopped, origin: temporary), .start,
            library: true, window: nil),
        Gate(
            "a temporary machine kept with its workspace starts",
            M(state: .stopped, origin: temporary, keepsWorkspace: true), .start, library: true, window: nil),
        Gate(
            "a failed temporary machine kept with its workspace starts",
            M(state: .failed, origin: temporary, keepsWorkspace: true), .start, library: true, window: nil),
        Gate(
            "the window of a stopped temporary machine does not start it", M(state: .stopped, origin: temporary),
            .start, library: nil, window: false),
        Gate(
            "a stopped spec-file machine starts from its window", M(state: .stopped, origin: .specFile), .start,
            library: nil, window: true),
        Gate(
            "a suspended spec-file machine resumes from its window", M(state: .suspended, origin: .specFile),
            .resume, library: nil, window: true),
        Gate(
            "a window that osmatesd has not described does not start", M(state: .stopped, origin: nil), .start,
            library: nil, window: false),
        Gate(
            "an installation's window does not start", M(state: .stopped, origin: .installation), .start,
            library: nil, window: false),
        Gate(
            "compaction blocks Start", M(state: .stopped, isCompacting: true), .start, library: false, window: nil),
        Gate(
            "compaction blocks Resume", M(state: .suspended, isCompacting: true), .resume, library: false,
            window: nil),
        Gate(
            "a start in flight blocks another", M(state: .stopped, isStarting: true), .start, library: nil,
            window: false),
        Gate("a running machine does not start", M(state: .running), .start, library: false, window: false),
        Gate(
            "a stopped Windows machine starts on its basic display", M(state: .stopped, system: .windows),
            .startWithBasicDisplay, library: true, window: true),
        Gate(
            "a suspended Windows machine resumes with its GPU", M(state: .suspended, system: .windows),
            .startWithBasicDisplay, library: false, window: false),
        Gate(
            "a Windows clone the library lists starts on its basic display",
            M(state: .stopped, origin: temporary, system: .windows), .startWithBasicDisplay, library: true,
            window: nil),
        Gate(
            "the window of a stopped Windows clone has no basic display start",
            M(state: .stopped, origin: temporary, system: .windows), .startWithBasicDisplay, library: nil,
            window: false),
        Gate(
            "a Windows spec file says itself whether it has the GPU",
            M(state: .stopped, origin: .specFile, system: .windows), .startWithBasicDisplay, library: nil,
            window: false),
        Gate(
            "a headless Windows machine has no basic display",
            M(state: .stopped, system: .windows, hasDisplay: false), .startWithBasicDisplay, library: false,
            window: false, .basicDisplayHasADisplay),
        Gate(
            "a Linux machine has no basic display", M(state: .stopped), .startWithBasicDisplay, library: false,
            window: false),
        Gate(
            "a stopped macOS machine starts in Recovery", M(state: .stopped, system: .macOS), .startInRecovery,
            library: true, window: true),
        Gate(
            "a failed macOS machine starts in Recovery", M(state: .failed, system: .macOS), .startInRecovery,
            library: true, window: true),
        Gate(
            "a suspended macOS machine keeps its memory", M(state: .suspended, system: .macOS), .startInRecovery,
            library: false, window: false),
        Gate(
            "a running macOS machine does not start in Recovery", M(state: .running, system: .macOS),
            .startInRecovery, library: false, window: false),
        Gate(
            "a macOS clone the library lists starts in Recovery",
            M(state: .stopped, origin: temporary, system: .macOS), .startInRecovery, library: true, window: nil),
        Gate(
            "a macOS spec file says itself where it starts", M(state: .stopped, origin: .specFile, system: .macOS),
            .startInRecovery, library: nil, window: false),
        Gate(
            "a Linux machine has no macOS Recovery", M(state: .stopped), .startInRecovery, library: false,
            window: false),
        Gate(
            "a Windows machine has no macOS Recovery", M(state: .stopped, system: .windows), .startInRecovery,
            library: false, window: false),
        Gate("a running machine pauses", M(state: .running), .pause, library: true, window: true),
        Gate(
            "a machine without its worker yet does not pause", M(state: .running, hasWorker: false), .pause,
            library: false, window: nil),
        Gate("a starting machine does not pause", M(state: .starting), .pause, library: false, window: false),
        Gate(
            "the person's pause resumes", M(state: .paused, pause: .person), .resume, library: true, window: true),
        Gate(
            "the Mac's sleep resumes", M(state: .paused, pause: .hostAsleep), .resume, library: true, window: true),
        Gate(
            "a full volume does not resume", M(state: .paused, pause: full), .resume, library: false, window: false),
        Gate(
            "a nearly full volume does not resume", M(state: .paused, pause: low), .resume, library: false,
            window: false),
        Gate(
            "an unsaved TPM does not resume", M(state: .paused, pause: tpm), .resume, library: false, window: false),
        Gate(
            "a pause without its worker does not resume", M(state: .paused, pause: .person, hasWorker: false),
            .resume, library: false, window: nil),
        Gate(
            "a machine that can save suspends", M(state: .running, canSuspend: true), .suspend, library: true,
            window: true),
        Gate(
            "a machine that cannot save does not suspend", M(state: .running), .suspend, library: false,
            window: false),
        Gate(
            "the person's pause suspends", M(state: .paused, pause: .person, canSuspend: true), .suspend,
            library: true, window: true),
        Gate(
            "a hold for room does not suspend", M(state: .paused, pause: low, canSuspend: true), .suspend,
            library: false, window: false),
        Gate(
            "the Mac's sleep keeps the suspend the person's",
            M(state: .paused, pause: .hostAsleep, canSuspend: true), .suspend, library: false, window: false),
        Gate(
            "a temporary machine does not suspend", M(state: .running, origin: temporary, canSuspend: true),
            .suspend, library: false, window: false, .temporaryIsDeleted),
        Gate(
            "a spec-file machine suspends from its window only",
            M(state: .running, origin: .specFile, canSuspend: true), .suspend, library: false, window: true),
        Gate(
            "a snapshot under way holds the suspend", M(state: .running, canSuspend: true, isTakingSnapshot: true),
            .suspend, library: nil, window: false),
        Gate("a running machine shuts down", M(state: .running), .shutDown, library: true, window: true),
        Gate(
            "the person's pause shuts down", M(state: .paused, pause: .person), .shutDown, library: true,
            window: true),
        Gate(
            "a machine held for room shuts down on the room it kept", M(state: .paused, pause: low), .shutDown,
            library: true, window: true),
        Gate(
            "the Mac's sleep shuts down", M(state: .paused, pause: .hostAsleep), .shutDown, library: true,
            window: true),
        Gate(
            "a full volume's hold does not shut down", M(state: .paused, pause: full), .shutDown, library: false,
            window: false, .shutDownOfAHeldMachine),
        Gate(
            "an unsaved TPM's hold does not shut down", M(state: .paused, pause: tpm), .shutDown, library: false,
            window: false, .shutDownOfAHeldMachine),
        Gate("a stopping machine does not shut down", M(state: .stopping), .shutDown, library: false, window: false),
        Gate(
            "a machine without its worker yet does not shut down", M(state: .running, hasWorker: false), .shutDown,
            library: false, window: nil),
        Gate("a running library machine restarts", M(state: .running), .restart, library: true, window: true),
        Gate(
            "a paused library machine restarts", M(state: .paused, pause: .person), .restart, library: true,
            window: true),
        Gate(
            "a temporary machine does not restart", M(state: .running, origin: temporary), .restart, library: false,
            window: false, .restartIsForLibraryMachines),
        Gate(
            "a spec-file machine does not restart", M(state: .running, origin: .specFile), .restart, library: false,
            window: false),
        Gate("a stopped machine does not restart", M(state: .stopped), .restart, library: false, window: false),
        Gate(
            "a running machine is forced to stop", M(state: .running), .forceStop, library: true, window: true,
            .forceStopWhileItRuns),
        Gate(
            "a held machine is forced to stop", M(state: .paused, pause: full), .forceStop, library: true,
            window: true, .forceStopWhileItRuns),
        Gate(
            "a paused machine is forced to stop", M(state: .paused, pause: .person), .forceStop, library: true,
            window: true, .forceStopWhileItRuns),
        Gate("a stopping machine is forced to stop", M(state: .stopping), .forceStop, library: true, window: true),
        Gate(
            "a starting machine is never forced to stop", M(state: .starting), .forceStop, library: false,
            window: false),
        Gate("a stopped machine is not forced", M(state: .stopped), .forceStop, library: false, window: false),
        Gate(
            "a start waiting in line is cancelled", M(state: .starting, waitsInLine: true), .cancelStart,
            library: true, window: nil),
        Gate(
            "a start not in line is not cancelled", M(state: .starting), .cancelStart, library: false, window: nil),
    ]

    static let windowsAndAgents: [Gate] = [
        Gate("a running machine shows its window", M(state: .running), .showWindow, library: true, window: nil),
        Gate(
            "a paused machine shows its window", M(state: .paused, pause: full), .showWindow, library: true,
            window: nil),
        Gate(
            "a machine shutting down keeps its window", M(state: .stopping), .showWindow, library: true, window: nil),
        Gate(
            "a headless machine has no window", M(state: .running, hasDisplay: false), .showWindow, library: false,
            window: nil),
        Gate("a stopped machine has no window", M(state: .stopped), .showWindow, library: false, window: nil),
        Gate(
            "a headless library machine opens in Terminal", M(state: .running, hasDisplay: false), .openTerminal,
            library: true, window: nil),
        Gate(
            "a library machine with a display opens in Terminal too", M(state: .running), .openTerminal,
            library: true, window: nil),
        Gate(
            "a temporary machine opens in Terminal", M(state: .running, origin: temporary), .openTerminal,
            library: true, window: nil),
        Gate(
            "ssh does not reach a spec-file machine", M(state: .running, origin: .specFile), .openTerminal,
            library: false, window: nil),
        Gate(
            "a paused guest answers no ssh", M(state: .paused, pause: .person), .openTerminal, library: false,
            window: nil),
        Gate(
            "the person takes control from a driving agent", M(state: .running, agent: .driving), .takeControl,
            library: true, window: true),
        Gate(
            "a driving agent is not resumed", M(state: .running, agent: .driving), .resumeAgent, library: false,
            window: false),
        Gate(
            "a paused agent is resumed", M(state: .running, agent: .paused), .resumeAgent, library: true,
            window: true),
        Gate(
            "a paused agent's machine is the person's already", M(state: .running, agent: .paused), .takeControl,
            library: false, window: false),
        Gate(
            "a suspended machine runs no agent to take from", M(state: .suspended, agent: .driving), .takeControl,
            library: false, window: false),
        Gate(
            "a suspended machine's session ends", M(state: .suspended, agent: .driving), .endAgentSession,
            library: true, window: true),
        Gate(
            "an agent's session ends", M(state: .running, agent: .paused), .endAgentSession, library: true,
            window: true),
        Gate("no lease, no session to end", M(state: .running), .endAgentSession, library: false, window: false),
        Gate(
            "a session snapshot is undone", M(state: .running, agent: .paused, canUndo: true), .undoAgentSession,
            library: nil, window: true),
        Gate(
            "without a session snapshot nothing is undone", M(state: .running, agent: .driving), .undoAgentSession,
            library: nil, window: false),
    ]

    static let snapshots: [Gate] = [
        Gate("a running machine is saved", M(state: .running), .takeSnapshot, library: true, window: true),
        Gate(
            "the person's pause is saved", M(state: .paused, pause: .person), .takeSnapshot, library: true,
            window: true),
        Gate(
            "a stopped machine is saved", M(state: .stopped), .takeSnapshot, library: true, window: true,
            .takeSnapshotOneRule),
        Gate(
            "a failed machine is saved", M(state: .failed), .takeSnapshot, library: true, window: true,
            .takeSnapshotOneRule),
        Gate(
            "a suspended machine is saved", M(state: .suspended), .takeSnapshot, library: true, window: true,
            .takeSnapshotOneRule),
        Gate("a starting machine is not saved", M(state: .starting), .takeSnapshot, library: false, window: false),
        Gate(
            "a start waiting in line is not saved", M(state: .starting, waitsInLine: true), .takeSnapshot,
            library: false, window: nil, .takeSnapshotOneRule),
        Gate(
            "a stopping machine is not saved", M(state: .stopping), .takeSnapshot, library: false, window: false,
            .takeSnapshotOneRule),
        Gate(
            "a hold for room is not saved", M(state: .paused, pause: low), .takeSnapshot, library: false,
            window: false, .takeSnapshotOneRule),
        Gate(
            "the Mac's sleep keeps the snapshot the person's", M(state: .paused, pause: .hostAsleep), .takeSnapshot,
            library: false, window: false, .takeSnapshotOneRule),
        Gate(
            "a temporary machine is never saved", M(state: .running, origin: temporary), .takeSnapshot,
            library: false, window: false, .takeSnapshotOneRule),
        Gate(
            "a spec-file machine has no snapshots", M(state: .running, origin: .specFile), .takeSnapshot,
            library: false, window: false),
        Gate(
            "a snapshot under way holds another", M(state: .running, isTakingSnapshot: true), .takeSnapshot,
            library: nil, window: false, .takeSnapshotOneRule),
        Gate(
            "a window osmatesd has not described takes none", M(state: .running, origin: nil), .takeSnapshot,
            library: nil, window: false),
        Gate(
            "a library machine has its Settings", M(state: .running), .openSettings, library: true, window: true),
        Gate(
            "a temporary machine has its Settings", M(state: .running, origin: temporary), .openSettings,
            library: true, window: true),
        Gate(
            "a spec-file machine has no Settings", M(state: .running, origin: .specFile), .openSettings,
            library: false, window: false),
        Gate(
            "a library machine has its Snapshots", M(state: .stopped), .showSnapshots, library: true, window: true),
        Gate(
            "a window osmatesd has not described has no Snapshots", M(state: .running, origin: nil), .showSnapshots,
            library: nil, window: false),
        Gate(
            "a spec-file machine's agent history", M(state: .running, origin: .specFile), .showActivity,
            library: true, window: true, .agentHistoryOfAnyMachine),
        Gate(
            "a spec-file machine's recordings", M(state: .running, origin: .specFile), .showRecordings,
            library: true, window: true, .agentHistoryOfAnyMachine),
        Gate(
            "a window osmatesd has not described shows its agent history", M(state: .running, origin: nil),
            .showActivity, library: nil, window: true, .agentHistoryOfAnyMachine),
        Gate(
            "an installation has no agent history", M(state: .running, origin: .installation), .showActivity,
            library: nil, window: false),
        Gate(
            "a library machine is shown in the library", M(state: .stopped), .showInLibrary, library: nil,
            window: true),
        Gate(
            "a running spec-file machine is shown in the library", M(state: .running, origin: .specFile),
            .showInLibrary, library: nil, window: true),
        Gate(
            "a stopped spec-file machine is not listed", M(state: .stopped, origin: .specFile), .showInLibrary,
            library: nil, window: false),
    ]

    static let disks: [Gate] = [
        Gate("a run that takes discs takes one", M(state: .running), .insertDisc, library: true, window: true),
        Gate(
            "a run that started without a disc takes none", M(state: .running, takesDiscs: false), .insertDisc,
            library: nil, window: false),
        Gate(
            "a shut-down library machine records its disc", M(state: .stopped), .insertDisc, library: true,
            window: true),
        Gate(
            "a stopped spec-file machine keeps no disc", M(state: .stopped, origin: .specFile), .insertDisc,
            library: nil, window: false),
        Gate(
            "a temporary machine the library lists records its disc", M(state: .stopped, origin: temporary),
            .insertDisc, library: true, window: nil),
        Gate(
            "the window of a stopped temporary machine takes no disc", M(state: .stopped, origin: temporary),
            .insertDisc, library: nil, window: false),
        Gate(
            "a paused machine keeps its disc", M(state: .paused, pause: .person), .insertDisc, library: false,
            window: false),
        Gate(
            "a suspended machine's memory holds its drive", M(state: .suspended), .insertDisc, library: false,
            window: false),
        Gate(
            "a disc change in flight blocks another", M(state: .running, isChangingDisc: true), .insertDisc,
            library: nil, window: false),
        Gate(
            "an installation's disc stays", M(state: .running, origin: .installation), .insertDisc, library: nil,
            window: false),
        Gate(
            "a run without a drive takes no disc", M(state: .running, hasDiscDrive: false), .insertDisc,
            library: nil, window: false),
        Gate("an empty drive ejects nothing", M(state: .running), .ejectDisc, library: false, window: false),
        Gate("a disc comes out", M(state: .running, disc: disc), .ejectDisc, library: true, window: true),
        Gate("a stopped machine compacts", M(state: .stopped), .compactDisk, library: true, window: nil),
        Gate("a suspended machine compacts", M(state: .suspended), .compactDisk, library: true, window: nil),
        Gate("a running machine does not compact", M(state: .running), .compactDisk, library: false, window: nil),
        Gate(
            "a compaction is not started twice", M(state: .stopped, isCompacting: true), .compactDisk,
            library: false, window: nil),
        Gate("a shut-down disk is exported", M(state: .stopped), .exportDisk, library: true, window: nil),
        Gate(
            "a suspended machine's disk is not exported", M(state: .suspended), .exportDisk, library: false,
            window: nil),
        Gate(
            "an export blocks a second export", M(state: .stopped, isExporting: true), .exportDisk, library: false,
            window: nil),
        Gate(
            "compaction blocks an export", M(state: .stopped, isCompacting: true), .exportDisk, library: false,
            window: nil),
        Gate("a stopped machine is deleted", M(state: .stopped), .delete, library: true, window: nil),
        Gate("a failed machine is deleted", M(state: .failed), .delete, library: true, window: nil),
        Gate("a suspended machine is deleted", M(state: .suspended), .delete, library: true, window: nil),
        Gate(
            "a kept temporary machine is deleted", M(state: .stopped, origin: temporary), .delete, library: true,
            window: nil),
        Gate("a running machine is not deleted", M(state: .running), .delete, library: false, window: nil),
        Gate(
            "compaction blocks Delete", M(state: .stopped, isCompacting: true), .delete, library: false, window: nil),
    ]

    static let gates = lifecycle + windowsAndAgents + snapshots + disks

    @Test(arguments: gates) func eachGateAnswersAsDecided(_ gate: Gate) throws {
        if let expected = gate.library {
            let condition = try #require(gate.machine.libraryCondition, "the library lists it")
            #expect(MachineActions(condition).allows(gate.action) == expected, "the library")
        }
        if let expected = gate.window {
            #expect(MachineActions(gate.machine.windowCondition).allows(gate.action) == expected, "the window")
        }
    }

    // Where the library and the window both know a machine, they answer alike: the spec-file suspend, which only its
    // window keeps, is the one difference, and it comes from a fact, not a surface.
    @Test(arguments: gates) func theLibraryAndTheWindowAgree(_ gate: Gate) {
        guard let library = gate.library, let window = gate.window else { return }
        #expect(library == window || gate.label == "a spec-file machine suspends from its window only")
    }

    @Test func everyDecisionHasItsRows() {
        let decided = Set(Self.gates.compactMap(\.decision))
        #expect(decided == Set(Decision.allCases))
    }

    @Test(arguments: gates) func theLibrarysEntryAndTheWindowsCommandsReadTheEngine(_ gate: Gate) {
        if let entry = gate.machine.entry {
            let actions = MachineActions(entry.condition)
            #expect(entry.canStart == (actions.allows(.start) || (entry.isSuspended && actions.allows(.resume))))
            #expect(entry.canStartWithBasicDisplay == actions.allows(.startWithBasicDisplay))
            #expect(entry.canStartInRecovery == actions.allows(.startInRecovery))
            #expect(entry.canPause == actions.allows(.pause))
            #expect(entry.canResumeMachine == (entry.isPaused && actions.allows(.resume)))
            #expect(entry.canSuspend == actions.allows(.suspend))
            #expect(entry.canShutDown == actions.allows(.shutDown))
            #expect(entry.canRestart == actions.allows(.restart))
            #expect(entry.canForceStop == actions.allows(.forceStop))
            #expect(entry.canShowWindow == actions.allows(.showWindow))
            #expect(entry.canOpenSSH == actions.allows(.openTerminal))
            #expect(entry.canTakeSnapshot == actions.allows(.takeSnapshot))
            #expect(entry.hasLibraryWindows == actions.allows(.openSettings))
            #expect(entry.canCompact == actions.allows(.compactDisk))
            #expect(entry.canExport == actions.allows(.exportDisk))
            #expect(entry.canDelete == actions.allows(.delete))
        }
        let commands = gate.machine.commands
        let actions = commands.actions
        #expect(commands.canShutDown == actions.allows(.shutDown))
        #expect(commands.canRestart == actions.allows(.restart))
        #expect(commands.canSuspend == actions.allows(.suspend))
        #expect(commands.canForceStop == actions.allows(.forceStop))
        #expect(commands.canTakeSnapshot == actions.allows(.takeSnapshot))
        #expect(commands.canChangeDisc == actions.allows(.insertDisc))
    }

    // The window's sheet reads `snapshotMemory`, so the window takes every snapshot the engine allows: a stopped or
    // failed machine's saves its disks, and memory starts on where the machine has it.
    @Test func theWindowTakesEverySnapshotTheEngineAllows() {
        for gate in Self.gates {
            let commands = gate.machine.commands
            #expect(commands.canTakeSnapshot == commands.actions.allows(.takeSnapshot), "\(gate.label)")
        }
        for state in [VirtualMachineState.stopped, .failed] {
            let machine = M(state: state)
            #expect(machine.commands.canTakeSnapshot, "\(state)")
            #expect(!MachineActions(machine.windowCondition).snapshotMemory.canInclude, "\(state)")
        }
        for machine in [M(state: .running), M(state: .paused, pause: .person), M(state: .suspended)] {
            #expect(machine.commands.canTakeSnapshot, "\(machine.state)")
            #expect(MachineActions(machine.windowCondition).snapshotMemory.includesByDefault, "\(machine.state)")
        }
    }

    // A start or a disc change from the window holds what the engine holds for them.
    @Test func theWindowsOwnWorkHoldsItsActions() {
        var condition = M(state: .stopped).windowCondition
        condition.isStartInFlight = true
        #expect(!MachineCommands(condition).canDoPrimary)
        #expect(!MachineCommands(condition).actions.allows(.startWithBasicDisplay))
        condition = M(state: .running).windowCondition
        condition.isChangingDisc = true
        #expect(!MachineCommands(condition).canChangeDisc)
    }

    @Test func refusalsSayWhy() throws {
        func refusal(_ machine: MachineScenario, _ action: MachineAction) -> MachineActionRefusal? {
            MachineActions(machine.windowCondition).refusal(of: action)
        }
        #expect(refusal(M(state: .paused, pause: Self.full), .shutDown) == .heldByHost(Self.full))
        #expect(refusal(M(state: .paused, pause: Self.full), .resume) == .heldByHost(Self.full))
        #expect(refusal(M(state: .running, origin: Self.temporary), .restart) == .origin(.temporary))
        #expect(refusal(M(state: .running, origin: nil), .takeSnapshot) == .origin(nil))
        #expect(refusal(M(state: .stopping), .takeSnapshot) == .phase(.stopping))
        #expect(refusal(M(state: .running, isTakingSnapshot: true), .takeSnapshot) == .snapshotPending)
        #expect(refusal(M(state: .stopped, isStarting: true), .start) == .starting)
        #expect(refusal(M(state: .stopped, origin: Self.temporary), .start) == .origin(.temporary))
        #expect(refusal(M(state: .running, takesDiscs: false), .insertDisc) == .disc(.atStart))
        #expect(refusal(M(state: .running, hasDiscDrive: false), .insertDisc) == .noDiscDrive)
        #expect(refusal(M(state: .running), .ejectDisc) == .noDisc)
        #expect(refusal(M(state: .running), .suspend) == .cannotSuspendNow)
        #expect(refusal(M(state: .running, agent: .paused), .takeControl) == .agentPaused)
        #expect(refusal(M(state: .running, agent: .driving), .resumeAgent) == .agentDriving)
        #expect(refusal(M(state: .running), .takeControl) == .noAgent)
        #expect(refusal(M(state: .stopped), .startWithBasicDisplay) == .notWindowsOnTheEngine)
        #expect(refusal(M(state: .stopped, system: .windows), .startInRecovery) == .notMacOS)
        #expect(refusal(M(state: .suspended, system: .macOS), .startInRecovery) == .phase(.suspended))
        #expect(refusal(M(state: .running, system: .macOS), .updateMacOS) == nil)
        #expect(refusal(M(state: .running), .updateMacOS) == .notMacOS)
        #expect(refusal(M(state: .stopped, system: .macOS), .updateMacOS) == .phase(.stopped))
        #expect(
            refusal(M(state: .running, origin: Self.temporary, system: .macOS), .updateMacOS) == .origin(.temporary))
        let headless = try #require(M(state: .running, system: .macOS, hasWorker: false).libraryCondition)
        #expect(MachineActions(headless).refusal(of: .updateMacOS) == .noWorker)
        #expect(refusal(M(state: .stopped, system: .windows, hasDisplay: false), .startWithBasicDisplay) == .noDisplay)
        let compacting = M(state: .stopped, isCompacting: true).libraryCondition.map(MachineActions.init)
        #expect(compacting?.refusal(of: .start) == .compacting && compacting?.refusal(of: .delete) == .compacting)
        let exporting = M(state: .stopped, isExporting: true).libraryCondition.map(MachineActions.init)
        #expect(exporting?.refusal(of: .exportDisk) == .exporting)
    }

    // Make Template is off while the edition leaves it out, and the context menu leaves it out (ADR-0179).
    @Test func makeTemplateWaitsForTheEdition() throws {
        var condition = try #require(M(state: .stopped).libraryCondition)
        #expect(MachineActions(condition).refusal(of: .makeTemplate) == nil)
        condition.leftOut = [.recordingExport]
        #expect(MachineActions(condition).refusal(of: .makeTemplate) == nil)
        condition.leftOut = [.templates]
        let free = MachineActions(condition)
        #expect(free.refusal(of: .makeTemplate) == .edition(.templates))
        #expect(free.allows(.start))
        #expect(free.items(in: .machineMenu).joined().first { $0.action == .makeTemplate }?.isEnabled == false)
        #expect(!free.items(in: .libraryContextMenu).joined().contains { $0.action == .makeTemplate })
    }

    // Compaction also holds a failure's recovery actions (ADR-0053, ADR-0104).
    @Test func compactionHoldsRecovery() throws {
        #expect(MachineActions(try #require(M(state: .failed).libraryCondition)).offersRecovery)
        #expect(!MachineActions(try #require(M(state: .failed, isCompacting: true).libraryCondition)).offersRecovery)
        #expect(!MachineActions(try #require(M(state: .running, origin: .specFile).libraryCondition)).offersRecovery)
    }

    @Test func aCreationOffersItsOwnActionsOnly() throws {
        // Its install window's Show in Library selects it.
        let creating = try creationEntry(.inProgress(step: .downloading(received: 1, total: 2), job: JobID()))
        #expect(MachineActions.available(creating.condition).map(\.action) == [.stopCreating, .showInLibrary])
        let stopping = try creationEntry(.inProgress(step: .stopping, job: nil))
        #expect(
            MachineActions.available(stopping.condition).map(\.action) == [.showInLibrary],
            "a creation whose worker ends is cancelled already")
        let interrupted = try creationEntry(.interrupted(.installerStopped))
        #expect(
            MachineActions.available(interrupted.condition).map(\.action) == [.resumeCreation, .delete, .showInLibrary])
        for entry in [creating, interrupted] {
            #expect(!entry.hasLibraryWindows && !entry.canTakeSnapshot && !entry.canStart)
            #expect(MachineActions(entry.condition).discBlock == .creating)
        }
    }

    // Take Snapshot saves memory where the machine has it: running, paused by the person, or suspended (ADR-0064).
    @Test func snapshotMemoryFollowsTheState() {
        let memory: [(MachineScenario, Bool)] = [
            (M(state: .running), true), (M(state: .paused, pause: .person), true), (M(state: .suspended), true),
            (M(state: .stopped), false), (M(state: .failed), false),
        ]
        for (machine, hasMemory) in memory {
            let choice = MachineActions(machine.windowCondition).snapshotMemory
            #expect(choice.canInclude == hasMemory && choice.includesByDefault == hasMemory, "\(machine.state)")
        }
    }

    // The window's clipboard menu and its toolbar item take a choice while the guest runs or is paused.
    @Test func clipboardChoicesWhileItRunsOrIsPaused() {
        for state in VirtualMachineState.allCases {
            let choosing = MachineActions(M(state: state, system: .windows).windowCondition).canChooseClipboard
            #expect(choosing == (state == .running || state == .paused), "\(state)")
        }
    }
}
