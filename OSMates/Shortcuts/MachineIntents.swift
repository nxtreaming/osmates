import AppIntents
import OSMatesDomain
import OSMatesPresentation

// Saved shortcuts name these types and their parameters; the foreground is for Open OSMates alone (ADR-0180).

struct StartMachineIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Machine"
    static let description = IntentDescription(
        "Starts a machine of your OSMates library, or continues one where it was suspended.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    @available(macOS 27.0, *)
    static let allowedExecutionTargets: ExecutionTargets = .main

    @Parameter(title: "Machine") var machine: MachineEntity
    // A shortcut turns it off for a machine started without its window.
    @Parameter(title: "Open Window", default: true) var opensWindow: Bool
    @Parameter(title: "Wait Until", default: .running) var readiness: StartReadiness
    @Dependency private var shortcuts: MachineShortcuts

    static var parameterSummary: some ParameterSummary {
        Summary("Start \(\.$machine)") {
            \.$opensWindow
            \.$readiness
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<MachineEntity> & ProvidesDialog {
        let id = try machine.machineID()
        let done = try await IntentRun.perform(self) { asker in
            try await shortcuts.start(id, opensWindow: opensWindow, until: readiness.readiness, asking: asker)
        }
        return .result(value: MachineEntity(done.machine), dialog: IntentRun.dialog(done))
    }
}

enum StartReadiness: String, AppEnum {
    case running, agent

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Readiness")
    static let caseDisplayRepresentations: [StartReadiness: DisplayRepresentation] = [
        .running: "It Runs",
        .agent: "Its Guest Agent Answers",
    ]

    var readiness: MachineReadiness {
        switch self {
        case .running: .running
        case .agent: .agent
        }
    }
}

struct ShutDownMachineIntent: AppIntent {
    static let title: LocalizedStringResource = "Shut Down Machine"
    static let description = IntentDescription(
        "Asks a machine to shut down, as OSMates does. A machine still running 30 seconds later is turned off, unless Windows is installing updates."
    )
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    @available(macOS 27.0, *)
    static let allowedExecutionTargets: ExecutionTargets = .main

    @Parameter(title: "Machine") var machine: MachineEntity
    @Dependency private var shortcuts: MachineShortcuts

    static var parameterSummary: some ParameterSummary {
        Summary("Shut down \(\.$machine)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<MachineEntity> & ProvidesDialog {
        let id = try machine.machineID()
        let done = try await IntentRun.perform(self) { asker in try await shortcuts.shutDown(id, asking: asker) }
        return .result(value: MachineEntity(done.machine), dialog: IntentRun.dialog(done))
    }
}

struct ForceStopMachineIntent: AppIntent {
    static let title: LocalizedStringResource = "Force Stop Machine"
    static let description = IntentDescription(
        "Turns a machine off at once, as a computer that loses power. It always asks first.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    @available(macOS 27.0, *)
    static let allowedExecutionTargets: ExecutionTargets = .main

    @Parameter(title: "Machine") var machine: MachineEntity
    @Dependency private var shortcuts: MachineShortcuts

    static var parameterSummary: some ParameterSummary {
        Summary("Force \(\.$machine) to stop")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<MachineEntity> & ProvidesDialog {
        let id = try machine.machineID()
        let done = try await IntentRun.perform(self) { asker in try await shortcuts.forceStop(id, asking: asker) }
        return .result(value: MachineEntity(done.machine), dialog: IntentRun.dialog(done))
    }
}

struct SuspendMachineIntent: AppIntent {
    static let title: LocalizedStringResource = "Suspend Machine"
    static let description = IntentDescription(
        "Saves a running machine’s memory and turns it off. Start Machine continues it where it was.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    @available(macOS 27.0, *)
    static let allowedExecutionTargets: ExecutionTargets = .main

    @Parameter(title: "Machine") var machine: MachineEntity
    @Dependency private var shortcuts: MachineShortcuts

    static var parameterSummary: some ParameterSummary {
        Summary("Suspend \(\.$machine)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<MachineEntity> & ProvidesDialog {
        let id = try machine.machineID()
        let done = try await IntentRun.perform(self) { asker in try await shortcuts.suspend(id, asking: asker) }
        return .result(value: MachineEntity(done.machine), dialog: IntentRun.dialog(done))
    }
}

struct TakeSnapshotIntent: AppIntent {
    static let title: LocalizedStringResource = "Take Snapshot"
    static let description = IntentDescription(
        "Takes a snapshot of a machine, with its memory while it has some, as the Snapshots view does.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    @available(macOS 27.0, *)
    static let allowedExecutionTargets: ExecutionTargets = .main

    @Parameter(title: "Machine") var machine: MachineEntity
    @Parameter(title: "Name", description: "Leave it empty to name the snapshot by the date and time.")
    var name: String?
    @Parameter(title: "Include Memory", default: true) var includesMemory: Bool
    @Dependency private var shortcuts: MachineShortcuts

    static var parameterSummary: some ParameterSummary {
        Summary("Take a snapshot of \(\.$machine)") {
            \.$name
            \.$includesMemory
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let id = try machine.machineID()
        let done = try await IntentRun.perform(self) { asker in
            try await shortcuts.takeSnapshot(of: id, named: name, includingMemory: includesMemory, asking: asker)
        }
        let taken = if case .snapshot(let record) = done.outcome { record.name } else { "" }
        return .result(value: taken, dialog: IntentRun.dialog(done))
    }
}
