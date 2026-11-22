import Foundation
import OSMatesDomain

// A clone that fails stops none of the others; a killed run's clones go with their owner, the run's process.
public struct TrajectoryBatch: Sendable {
    public struct Timing: Sendable {
        // How long a clone's recordings are waited for to close once it is deleted, and how often they are read.
        public var recordingsClose: Duration
        public var poll: Duration

        public init(recordingsClose: Duration = .seconds(30), poll: Duration = .milliseconds(500)) {
            self.recordingsClose = recordingsClose
            self.poll = poll
        }
    }

    public enum Event: Sendable {
        case cloning(clone: String)
        case starting(clone: String)
        case agent(clone: String)
        case checking(clone: String)
        case deleting(clone: String)
        case ended(TrajectoryCloneResult)
    }

    public typealias Events = @Sendable (Event) async -> Void

    private let machines: any TrajectoryMachines
    private let programs: any AgentPrograms
    private let entries: any TrajectoryEntryWriting
    private let editions: any EditionSource
    // The run's process, which owns its clones.
    private let owner: Int32
    private let timing: Timing

    public init(
        machines: any TrajectoryMachines, programs: any AgentPrograms, entries: any TrajectoryEntryWriting,
        editions: any EditionSource, owner: Int32, timing: Timing = Timing()
    ) {
        self.machines = machines
        self.programs = programs
        self.entries = entries
        self.editions = editions
        self.owner = owner
        self.timing = timing
    }

    // The source as the library has it and how many of its clones run at once; `check` is the check script's bytes.
    public func plan(_ request: TrajectoryRunRequest, check: Data? = nil) async throws -> TrajectoryPlan {
        try await editions.require(.trajectories, .add)
        guard TrajectoryRunRequest.counts.contains(request.count) else {
            throw ServiceError.invalidInput(
                "A run has \(TrajectoryRunRequest.counts.lowerBound) to \(TrajectoryRunRequest.counts.upperBound) "
                    + "clones.")
        }
        guard !request.agent.isEmpty else { throw ServiceError.invalidInput("A run needs an agent's program.") }
        guard TrajectoryTask.isID(request.task.id) else {
            throw ServiceError.invalidInput(
                "\(request.task.id) is not a task id: 1 to 128 letters, digits, dots, underscores and hyphens.")
        }
        guard !request.task.instruction.isEmpty,
            request.task.instruction.utf8.count <= TrajectoryTask.maximumInstruction
        else {
            throw ServiceError.invalidInput(
                "A task's text is 1 to \(TrajectoryTask.maximumInstruction) bytes of UTF-8.")
        }
        let source = try await machines.source(named: request.source)
        let limits = MatrixLimits(parallel: request.parallel, host: source.hostMemory, inUse: source.inUse)
        var request = request
        request.task.machine = source.name
        return TrajectoryPlan(
            request: request, source: source,
            concurrent: limits.concurrent(request.count, system: source.system, memorySize: source.memorySize),
            check: check)
    }

    public func run(_ plan: TrajectoryPlan, events: @escaping Events = { _ in }) async -> TrajectoryRunResult {
        let started = Date.now
        let clock = ContinuousClock.now
        var results: [Int: TrajectoryCloneResult] = [:]
        await withTaskGroup(of: TrajectoryCloneResult.self) { group in
            var next = 1
            var running = 0
            while true {
                while !Task.isCancelled, running < plan.concurrent, next <= plan.request.count {
                    let index = next
                    group.addTask { await perform(index, of: plan, events) }
                    next += 1
                    running += 1
                }
                guard let result = await group.next() else { break }
                running -= 1
                results[result.index] = result
                await events(.ended(result))
            }
        }
        let clones = (1...plan.request.count).map { index in
            results[index]
                ?? TrajectoryCloneResult(
                    index: index, clone: plan.names.clone(index),
                    outcome: TrajectoryOutcome(result: .cancelled, detail: "The run ended before this clone started."),
                    deleted: true)
        }
        return TrajectoryRunResult(
            task: plan.request.task, source: plan.source.name, folder: plan.request.folder, started: started,
            elapsed: Milliseconds(ContinuousClock.now - clock), concurrent: plan.concurrent, clones: clones)
    }

    private func perform(_ index: Int, of plan: TrajectoryPlan, _ events: Events) async -> TrajectoryCloneResult {
        let clone = plan.names.clone(index)
        let clock = ContinuousClock.now
        let started = Date.now
        var result = TrajectoryCloneResult(
            index: index, clone: clone,
            outcome: TrajectoryOutcome(result: .cancelled, detail: "The run ended before this clone started."))
        guard !Task.isCancelled else {
            result.deleted = true
            return result
        }
        var id: VirtualMachineID?
        do {
            await events(.cloning(clone: clone))
            try await machines.clone(plan.source.name, as: clone, owner: owner)
            id = try await machines.identifier(of: clone)
            await events(.starting(clone: clone))
            try await machines.start(clone)
            await events(.agent(clone: clone))
            let agent = try await runAgent(index, clone, plan)
            result.agent = agent
            if let check = plan.check {
                await events(.checking(clone: clone))
                let state = try await machines.check(check, in: clone, limit: TrajectoryRunRequest.checkTimeout)
                result.check = state
                result.outcome = .judged(
                    by: .check, exitCode: state.exitCode, signal: state.signal, timedOut: state.timedOut)
            } else {
                result.outcome = .judged(
                    by: .agent, exitCode: agent.exitCode, signal: agent.signal, timedOut: agent.timedOut)
            }
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            result.outcome = TrajectoryOutcome(
                result: cancelled ? .cancelled : .error, detail: ServiceError.text(of: error).description)
            if !cancelled {
                result.failure = ServiceFailure(explanation: Explanation(error))
            }
        }
        await events(.deleting(clone: clone))
        result.deleted = await delete(clone, problems: &result.problems)
        if let id, !Task.isCancelled, result.outcome.result != .cancelled {
            await write(id, of: index, plan, started: started, into: &result)
        }
        result.elapsed = Milliseconds(ContinuousClock.now - clock)
        return result
    }

    // In the entry's folder, which the clone's first recording becomes.
    private func runAgent(_ index: Int, _ clone: String, _ plan: TrajectoryPlan) async throws -> TrajectoryAgentRun {
        let folder = plan.request.folder + "/" + clone
        let started = ContinuousClock.now
        let exit = try await programs.run(
            plan.request.agent,
            environment: plan.request.environment(clone: clone, index: index, entry: folder),
            in: plan.request.workingDirectory, output: folder + "/" + TrajectoryPaths.agentOutput,
            errors: folder + "/" + TrajectoryPaths.agentErrors, within: plan.request.timeout)
        return TrajectoryAgentRun(
            command: plan.request.agent, exitCode: exit.exitCode, signal: exit.signal, timedOut: exit.timedOut,
            elapsed: Milliseconds(ContinuousClock.now - started))
    }

    // Out of the run's cancel, so that a cancelled clone still goes.
    private func delete(_ clone: String, problems: inout [String]) async -> Bool {
        let machines = machines
        let deleted = await Task { () -> Result<Bool, any Error> in
            do {
                _ = try await machines.delete(clone)
                return .success(true)
            } catch {
                return .failure(error)
            }
        }.value
        switch deleted {
        case .success: return true
        case .failure(let error):
            let said = ServiceError.text(of: error).description
            let reason = said.hasSuffix(".") ? String(said.dropLast()) : said
            problems.append(
                "\(clone) could not be deleted: \(reason). osmatesd deletes it once this run ends, as its owner.")
            return false
        }
    }

    // Each recorded session of the clone, oldest first, once its deletion closed them.
    private func write(
        _ id: VirtualMachineID, of index: Int, _ plan: TrajectoryPlan, started: Date,
        into result: inout TrajectoryCloneResult
    ) async {
        let recordings = await closed(id, problems: &result.problems)
        guard !recordings.isEmpty else {
            result.problems.append(
                "\(result.clone) has no recording: the agent made no call on it that a recording keeps.")
            return
        }
        for (number, recording) in recordings.enumerated() {
            let name = plan.names.entry(of: result.clone, session: number + 1)
            let first = number == 0
            let draft = TrajectoryEntryDraft(
                id: "\(plan.request.task.id)-\(name)", task: plan.request.task, outcome: result.outcome,
                agent: first ? result.agent : nil,
                files: first && result.agent != nil ? [TrajectoryPaths.agentOutput, TrajectoryPaths.agentErrors] : [],
                started: first ? started : recording.opened, ended: first ? Date.now : recording.closed)
            do {
                _ = try await entries.write(recording.id, as: draft, to: plan.request.folder + "/" + name)
                result.entries.append(name)
            } catch {
                result.problems.append(
                    "\(recording.id) could not be written as an entry: \(ServiceError.text(of: error)).")
            }
        }
    }

    private func closed(_ id: VirtualMachineID, problems: inout [String]) async -> [RecordingSummary] {
        let deadline = ContinuousClock.now + timing.recordingsClose
        var recordings: [RecordingSummary] = []
        while true {
            do {
                recordings = try await machines.recordings(of: id).sorted { ($0.opened, $0.id) < ($1.opened, $1.id) }
            } catch {
                problems.append("The clone's recordings could not be listed: \(ServiceError.text(of: error)).")
                return []
            }
            guard recordings.contains(where: \.isOpen), ContinuousClock.now < deadline else { break }
            try? await Task.sleep(for: timing.poll)
        }
        let open = recordings.filter(\.isOpen)
        if !open.isEmpty {
            problems.append(
                "\(open.map(\.id.description).joined(separator: ", ")) did not close within "
                    + "\(timing.recordingsClose.components.seconds) s, so no entry was written for it.")
        }
        return recordings.filter { !$0.isOpen }
    }
}

// A run as it goes: the source as the library had it and how many clones run at once.
public struct TrajectoryPlan: Hashable, Sendable {
    public var request: TrajectoryRunRequest
    public var source: TrajectorySource
    public var concurrent: Int
    public var check: Data?
    public var names: TrajectoryNames

    public init(
        request: TrajectoryRunRequest, source: TrajectorySource, concurrent: Int, check: Data? = nil,
        names: TrajectoryNames = TrajectoryNames()
    ) {
        self.request = request
        self.source = source
        self.concurrent = concurrent
        self.check = check
        self.names = names
    }
}
