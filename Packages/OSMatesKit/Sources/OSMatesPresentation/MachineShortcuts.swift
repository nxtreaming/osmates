import Foundation
import OSMatesApplication
import OSMatesDomain

// The App Intents' logic over the app's one connection, by the engine's rules (ADR-0180).
public struct MachineShortcuts: Sendable {
    public struct Timing: Sendable {
        public var shutdownWait: Duration
        public var startingWait: Duration
        // As long as a start job waits for a silent guest agent.
        public var agentWait: Duration
        public var eventWait: Duration
        public var jobWait: Duration

        public init(
            shutdownWait: Duration, startingWait: Duration, agentWait: Duration, eventWait: Duration,
            jobWait: Duration
        ) {
            self.shutdownWait = shutdownWait
            self.startingWait = startingWait
            self.agentWait = agentWait
            self.eventWait = eventWait
            self.jobWait = jobWait
        }

        public static let standard = Timing(
            shutdownWait: .seconds(180), startingWait: .seconds(120), agentWait: .seconds(180),
            eventWait: .seconds(10), jobWait: .seconds(30))
    }

    public struct Done: Hashable, Sendable {
        public enum Outcome: Hashable, Sendable {
            case started, resumed, agentAnswers, alreadyRunning
            case paused, shuttingDown
            case shutDown
            case stillShuttingDown(ShutdownWait?)
            case forcedOff
            case startCancelled
            case notRunning
            // Only the app discards a suspended machine's memory (ADR-0064).
            case keepsItsMemory
            case suspended, alreadySuspended
            case snapshot(SnapshotRecord)
        }

        public var machine: LibraryEntry
        public var outcome: Outcome

        public init(_ machine: LibraryEntry, _ outcome: Outcome) {
            self.machine = machine
            self.outcome = outcome
        }
    }

    // Each throws when nobody can answer, as in an automation.
    public struct Asker: Sendable {
        // Nil for Cancel.
        public var choose: @Sendable (Explanation, [RecoveryAction]) async throws -> RecoveryAction?
        public var confirmForceStop: @Sendable (LibraryEntry, StopPolicy.ForceStopWarning) async throws -> Void
        public var openApp: @Sendable (Explanation) async throws -> Void
        public var open: @Sendable (RecoveryAction) async -> Void

        public init(
            choose: @escaping @Sendable (Explanation, [RecoveryAction]) async throws -> RecoveryAction?,
            confirmForceStop: @escaping @Sendable (LibraryEntry, StopPolicy.ForceStopWarning) async throws -> Void,
            openApp: @escaping @Sendable (Explanation) async throws -> Void,
            open: @escaping @Sendable (RecoveryAction) async -> Void
        ) {
            self.choose = choose
            self.confirmForceStop = confirmForceStop
            self.openApp = openApp
            self.open = open
        }
    }

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let agent: any LaunchAgentControl
    private let isOnReadOnlyVolume: Bool
    private let isCommandLaunch: Bool
    private let timing: Timing

    // `isCommandLaunch`: this launch registers, unregisters or finishes an update, and quits then.
    public init(
        service: any VirtualMachineService, jobs: any JobService, agent: any LaunchAgentControl,
        isOnReadOnlyVolume: Bool, isCommandLaunch: Bool, timing: Timing = .standard
    ) {
        self.service = service
        self.jobs = jobs
        self.agent = agent
        self.isOnReadOnlyVolume = isOnReadOnlyVolume
        self.isCommandLaunch = isCommandLaunch
        self.timing = timing
    }

    // MARK: - Machines

    // Temporary machines too, as the library lists them.
    public func machines() async throws -> [LibraryEntry] {
        try await AuditContext.$origin.withValue(.shortcuts) {
            do {
                try readiness()
                return try await listed()
            } catch {
                throw try Self.failure(for: error)
            }
        }
    }

    // `osmates run` and agents make and drop temporary machines.
    public func suggestedMachines() async throws -> [LibraryEntry] {
        try await machines().filter { !$0.isTemporary }
    }

    public func machines(for ids: [VirtualMachineID]) async throws -> [LibraryEntry] {
        let listed = try await machines()
        return ids.compactMap { id in listed.first { $0.id == id } }
    }

    // The machine of that very name or host name first, so Siri's "Start dev" never means "dev2" (ADR-0235).
    public func machines(matching text: String) async throws -> [LibraryEntry] {
        let listed = try await machines()
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let named = listed.filter { entry in
            [entry.name, entry.hostName].contains { $0?.compare(text, options: options) == .orderedSame }
        }
        guard named.isEmpty else { return named }
        return listed.filter { entry in
            [entry.name, entry.hostName].contains { $0?.range(of: text, options: options) != nil }
        }
    }

    // MARK: - Actions

    public func start(
        _ id: VirtualMachineID, opensWindow: Bool, until readiness: MachineReadiness, asking asker: Asker
    ) async throws -> Done {
        try await action(asking: asker, retrying: [.start]) { chosen in
            let machine = try await entry(id)
            switch machine.condition.phase {
            case .running:
                guard readiness == .agent else { return Done(machine, .alreadyRunning) }
                return try await guestAgent(of: machine)
            case .starting, .waitingToStart:
                var after = machine
                if machine.condition.phase == .waitingToStart || readiness == .running {
                    after = try await follow(id) { !Self.isStarting($0) }
                    guard after.condition.phase == .running else { throw Self.notStarted(after) }
                }
                guard readiness == .agent else { return Done(after, .started) }
                return try await guestAgent(of: after)
            case .paused:
                return Done(machine, .paused)
            case .stopping:
                return Done(machine, .shuttingDown)
            case .stopped, .failed, .suspended, .offline, .creating, .creationInterrupted:
                let action: MachineAction = machine.isSuspended ? .resume : .start
                if let refusal = machine.actions.refusal(of: action) {
                    throw ShortcutFailure.refused(action, refusal, machine: machine)
                }
                var options = StartOptions(opensWindow: opensWindow)
                if case .start(_, let withoutNetwork, let queue)? = chosen {
                    options.withoutNetwork = withoutNetwork
                    options.queue = queue
                }
                // By ID, as the library starts: the listing may still have a name the machine gave up since.
                _ = try await finish(
                    jobs.startJob(.startMachine(name: id.description, readiness: readiness, options: options)))
                let outcome: Done.Outcome =
                    readiness == .agent ? .agentAnswers : machine.isSuspended ? .resumed : .started
                return Done(try await entry(id), outcome)
            }
        }
    }

    // The library's Shut Down, which turns a guest still running 30 seconds later off (ADR-0060).
    public func shutDown(_ id: VirtualMachineID, asking asker: Asker) async throws -> Done {
        try await action(asking: asker) { _ in
            let machine = try await settled(id, for: .shutDown)
            if let done = Self.alreadyOff(machine) { return done }
            switch machine.condition.phase {
            case .waitingToStart: return try await cancelStart(machine)
            case .stopping: return try await untilOff(machine, outcome: .shutDown)
            default: break
            }
            let actions = machine.actions
            if let refusal = actions.refusal(of: .shutDown) {
                // A guest the host holds at a write cannot answer, so its Shut Down cuts its power (ADR-0073).
                guard machine.condition.hostHold != nil, actions.allows(.forceStop) else {
                    throw ShortcutFailure.refused(.shutDown, refusal, machine: machine)
                }
                return try await force(machine, asking: asker)
            }
            try await service.stop(id)
            return try await untilOff(machine, outcome: .shutDown)
        }
    }

    public func forceStop(_ id: VirtualMachineID, asking asker: Asker) async throws -> Done {
        try await action(asking: asker) { _ in
            let machine = try await settled(id, for: .forceStop)
            if let done = Self.alreadyOff(machine) { return done }
            if machine.condition.phase == .waitingToStart { return try await cancelStart(machine) }
            if let refusal = machine.actions.refusal(of: .forceStop) {
                throw ShortcutFailure.refused(.forceStop, refusal, machine: machine)
            }
            return try await force(machine, asking: asker)
        }
    }

    public func suspend(_ id: VirtualMachineID, asking asker: Asker) async throws -> Done {
        try await action(asking: asker) { _ in
            let machine = try await settled(id, for: .suspend)
            switch machine.condition.phase {
            case .stopped, .failed, .waitingToStart: return Done(machine, .notRunning)
            case .suspended: return Done(machine, .alreadySuspended)
            case .stopping: return Done(machine, .shuttingDown)
            default: break
            }
            if let refusal = machine.actions.refusal(of: .suspend) {
                throw ShortcutFailure.refused(.suspend, refusal, machine: machine)
            }
            _ = try await service.suspendMachine(named: id.description)
            return Done(try await entry(id), .suspended)
        }
    }

    // No name is the date and time, as the Snapshots sheet takes it (ADR-0079). A running Windows machine whose disk
    // may stall it is snapshotted once the person says to go ahead (ADR-0053).
    public func takeSnapshot(
        of id: VirtualMachineID, named name: String?, includingMemory: Bool, asking asker: Asker
    ) async throws -> Done {
        try await action(asking: asker, retrying: [.snapshotWithoutMemory, .goAheadWhileRunning]) { chosen in
            let machine = try await settled(id, for: .takeSnapshot)
            let actions = machine.actions
            if let refusal = actions.refusal(of: .takeSnapshot) {
                throw ShortcutFailure.refused(.takeSnapshot, refusal, machine: machine)
            }
            let memory =
                includingMemory && chosen?.kind != .snapshotWithoutMemory && actions.snapshotMemory.canInclude
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let request = JobRequest.snapshot(
                machine: id.description, name: trimmed.isEmpty ? nil : trimmed, includingMemory: memory,
                force: chosen?.kind == .goAheadWhileRunning)
            guard case .snapshot(let record)? = try await finish(jobs.startJob(request)) else {
                throw ServiceError.snapshotFailed("The snapshot's job ended without its snapshot.")
            }
            return Done(try await entry(id), .snapshot(record))
        }
    }

    // MARK: - Failures

    // Nothing that discards, and no plain retry, which is running the shortcut again (ADR-0104).
    public static func choices(in explanation: Explanation, retrying kinds: Set<RecoveryAction.Kind>)
        -> [RecoveryAction]
    {
        explanation.actions.filter { action in
            switch action {
            case .start(_, let withoutNetwork, let queue): kinds.contains(.start) && (withoutNetwork || queue)
            case .snapshotWithoutMemory: kinds.contains(.snapshotWithoutMemory)
            case .goAheadWhileRunning(_, .snapshot): kinds.contains(.goAheadWhileRunning)
            case .openLoginItems, .openPage, .accountSettings: true
            default: false
            }
        }
    }

    // The library shows the person what to do.
    private static let opensApp: Set<String> = ["otherBuild", "updatePending", "serviceUnreachable"]

    static func failure(for error: any Error) throws -> ShortcutFailure {
        if let failure = error as? ShortcutFailure { return failure }
        if error is CancellationError { throw error }
        let explanation = Explanation(error)
        return .explained(explanation, opensApp: opensApp.contains(explanation.code ?? ""))
    }

    // A declined Force Stop ends the action with the system's own error.
    private struct Declined: Error {
        var error: any Error
    }

    // A chosen retry runs once, and its own failure ends the action.
    private func action(
        asking asker: Asker, retrying kinds: Set<RecoveryAction.Kind> = [],
        _ body: (RecoveryAction?) async throws -> Done
    ) async throws -> Done {
        try await AuditContext.$origin.withValue(.shortcuts) {
            do {
                try readiness()
                return try await body(nil)
            } catch let declined as Declined {
                throw declined.error
            } catch {
                let failure = try Self.failure(for: error)
                guard let chosen = await answer(failure, asking: asker, retrying: kinds) else { throw failure }
                do {
                    return try await body(chosen)
                } catch let declined as Declined {
                    throw declined.error
                } catch {
                    throw try Self.failure(for: error)
                }
            }
        }
    }

    // Nil once the failure ends the action.
    private func answer(_ failure: ShortcutFailure, asking asker: Asker, retrying kinds: Set<RecoveryAction.Kind>) async
        -> RecoveryAction?
    {
        guard case .explained(let explanation, let opensApp) = failure else { return nil }
        if opensApp {
            try? await asker.openApp(explanation)
            return nil
        }
        let choices = Self.choices(in: explanation, retrying: kinds)
        guard !choices.isEmpty, let chosen = try? await asker.choose(explanation, choices),
            choices.contains(chosen)
        else { return nil }
        if kinds.contains(chosen.kind) { return chosen }
        await asker.open(chosen)
        return nil
    }

    // Registering stays the person's choice in the library (ADR-0106).
    private func readiness() throws {
        if isCommandLaunch {
            throw ShortcutFailure.explained(BackgroundServiceProblem.changing, opensApp: false)
        }
        if isOnReadOnlyVolume {
            throw ShortcutFailure.explained(BackgroundServiceProblem.readOnlyVolume.explanation, opensApp: false)
        }
        switch agent.status {
        case .enabled:
            return
        case .notRegistered:
            throw ShortcutFailure.explained(BackgroundServiceProblem.notRegistered, opensApp: true)
        case .requiresApproval:
            throw ShortcutFailure.explained(BackgroundServiceProblem.waitingForApproval.explanation, opensApp: false)
        }
    }

    // MARK: - Parts of the actions

    private func listed() async throws -> [LibraryEntry] {
        LibraryEntry.items(from: try await service.library(), templates: []).filter { machine in
            !machine.isCreation && machine.isInLibrary && !machine.isTemplate
        }
    }

    private func entry(_ id: VirtualMachineID) async throws -> LibraryEntry {
        guard let machine = try await listed().first(where: { $0.id == id }) else { throw ShortcutFailure.notInLibrary }
        return machine
    }

    private static func isStarting(_ machine: LibraryEntry) -> Bool {
        machine.condition.phase == .starting || machine.condition.phase == .waitingToStart
    }

    // The library takes none of these actions from a machine that starts.
    private func settled(_ id: VirtualMachineID, for action: MachineAction) async throws -> LibraryEntry {
        let machine = try await entry(id)
        guard machine.condition.phase == .starting else { return machine }
        let after = try await follow(id, within: timing.startingWait) { $0.condition.phase != .starting }
        if after.condition.phase == .starting {
            throw ShortcutFailure.refused(action, .phase(.starting), machine: after)
        }
        if after.condition.phase == .failed, let failure = after.failure {
            throw ShortcutFailure.explained(failure, opensApp: false)
        }
        return after
    }

    private static func notStarted(_ machine: LibraryEntry) -> ShortcutFailure {
        if let failure = machine.failure { return .explained(failure, opensApp: false) }
        return .refused(.start, .phase(machine.condition.phase), machine: machine)
    }

    private static func alreadyOff(_ machine: LibraryEntry) -> Done? {
        switch machine.condition.phase {
        case .stopped, .failed: Done(machine, .notRunning)
        case .suspended: Done(machine, .keepsItsMemory)
        default: nil
        }
    }

    // As the start job waits, also while the machine starts (ADR-0071).
    private func guestAgent(of machine: LibraryEntry) async throws -> Done {
        _ = try await service.readyGuest(machine.id, timeout: timing.agentWait)
        return Done(try await entry(machine.id), .agentAnswers)
    }

    // Cancel Start: a stop takes a waiting start out of the line.
    private func cancelStart(_ machine: LibraryEntry) async throws -> Done {
        if let refusal = machine.actions.refusal(of: .cancelStart) {
            throw ShortcutFailure.refused(.cancelStart, refusal, machine: machine)
        }
        try await service.stop(machine.id)
        return Done(try await entry(machine.id), .startCancelled)
    }

    // The question may wait for minutes.
    private func force(_ machine: LibraryEntry, asking asker: Asker) async throws -> Done {
        do {
            try await asker.confirmForceStop(machine, StopPolicy.forceStopWarning(machine.shutdownWait))
        } catch {
            throw Declined(error: error)
        }
        let now = try await entry(machine.id)
        if let done = Self.alreadyOff(now) { return done }
        try await service.stop(now.id, force: true)
        return try await untilOff(now, outcome: .forcedOff)
    }

    // A temporary machine leaves the library once it is off.
    private func untilOff(_ machine: LibraryEntry, outcome: Done.Outcome) async throws -> Done {
        do {
            let after = try await follow(machine.id, within: timing.shutdownWait) { $0.condition.phase.isOff }
            return Done(after, after.condition.phase.isOff ? outcome : .stillShuttingDown(after.shutdownWait))
        } catch ShortcutFailure.notInLibrary where machine.isTemporary {
            return Done(machine, outcome)
        }
    }

    // The library's long poll; cancelling the shortcut ends only the wait.
    private func follow(
        _ id: VirtualMachineID, within limit: Duration? = nil, until isDone: (LibraryEntry) -> Bool
    ) async throws -> LibraryEntry {
        let deadline = limit.map { ContinuousClock.now + $0 }
        var after = try await service.events(after: nil, of: id.description, waiting: .zero).last?.sequence ?? 0
        while true {
            let machine = try await entry(id)
            if isDone(machine) { return machine }
            var wait = timing.eventWait
            if let deadline {
                let left = deadline - ContinuousClock.now
                if left <= .zero { return machine }
                wait = min(wait, left)
            }
            after = try await service.events(after: after, of: id.description, waiting: wait).last?.sequence ?? after
            try Task.checkCancellation()
        }
    }

    private func finish(_ started: JobStatus) async throws -> JobResult? {
        var status = started
        while !status.state.isFinal {
            status = try await jobs.job(started.id, waiting: timing.jobWait)
        }
        if let failure = status.failure { throw failure }
        if status.state == .cancelled { throw ServiceError.jobCancelled(status.id) }
        return status.result
    }
}

// The engine's refusal, which the app words, or osmatesd's explanation (ADR-0104).
public enum ShortcutFailure: Error, Hashable, Sendable {
    case refused(MachineAction, MachineActionRefusal, machine: LibraryEntry)
    case explained(Explanation, opensApp: Bool)
    case notInLibrary
}
