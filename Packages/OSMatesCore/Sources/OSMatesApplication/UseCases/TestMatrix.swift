import Foundation
import OSMatesDomain
import Synchronization

// One program in a throwaway clone of each of several machines, as many at once as `MatrixLimits` lets run (ADR-0185).
// Each machine's run is a run job of osmatesd, which deletes its clone whatever happens, its successor too after a
// restart (ADR-0124). A machine that fails stops none of the others. A cancel cancels every run and waits for each to
// delete its clone; the machines not started yet never start.
public struct TestMatrix: Sendable {
    public struct Timing: Sendable {
        // How often a run's job is read, which is how soon a step shows.
        public var poll: Duration
        // How long a cancelled run is waited for while it deletes its clone.
        public var cancelWait: Duration

        public init(poll: Duration = .seconds(1), cancelWait: Duration = .seconds(5 * 60)) {
            self.poll = poll
            self.cancelWait = cancelWait
        }
    }

    public enum Event: Sendable {
        case started(machine: String, job: JobID)
        case step(machine: String, RunStep)
        case cancelling(machine: String)
        case ended(MatrixMachineResult)
    }

    public typealias Events = @Sendable (Event) async -> Void
    // A machine's stream as it is read, for its file.
    public typealias Output = @Sendable (_ machine: String, GuestOutputStream, Data) async throws -> Void

    private let machines: any VirtualMachineService
    private let jobs: any JobService
    private let editions: any EditionSource
    private let timing: Timing

    public init(
        machines: any VirtualMachineService, jobs: any JobService, editions: any EditionSource,
        timing: Timing = Timing()
    ) {
        self.machines = machines
        self.jobs = jobs
        self.editions = editions
        self.timing = timing
    }

    // Each machine as the library has it, its run, and the memory the machines that run now leave the matrix.
    public func plan(_ request: MatrixRequest) async throws -> MatrixPlan {
        try await editions.require(.testMatrix, .add)
        guard !request.machines.isEmpty else { throw ServiceError.invalidInput("A matrix needs a machine.") }
        let listing = try await machines.library()
        var entries: [MatrixEntry] = []
        for name in request.machines {
            let listed = listing.machines.first { listed in
                listed.configuration?.name == name
                    || listed.status.id.description.caseInsensitiveCompare(name) == .orderedSame
            }
            guard let listed, let machine = listed.configuration else { throw ServiceError.noSuchMachine(name) }
            guard !entries.contains(where: { $0.machine == machine.name }) else {
                throw ServiceError.invalidInput("\(machine.name) is in the matrix twice.")
            }
            guard let run = request.run(of: machine.name, system: machine.operatingSystem) else {
                throw ServiceError.invalidInput(
                    "No script runs on \(machine.name), a \(machine.operatingSystem.rawValue) machine: a .ps1, .cmd or "
                        + ".bat script runs on Windows, any other on Linux and macOS.")
            }
            entries.append(
                MatrixEntry(
                    machine: machine.name, operatingSystem: machine.operatingSystem, memorySize: machine.memorySize,
                    run: run))
        }
        let names = request.copiesOut.map(GuestFile.lastComponent)
        if let twice = names.first(where: { name in names.count { $0 == name } > 1 }) {
            throw ServiceError.invalidInput("Two copies out end in \(twice), which would land in one file.")
        }
        let inUse = listing.machines.filter { !$0.status.state.isFinal }.compactMap(\.configuration?.memorySize)
            .reduce(0, +)
        let host = try await machines.status().host.memorySize
        return MatrixPlan(
            entries: entries, limits: MatrixLimits(parallel: request.parallel, host: host, inUse: inUse),
            folder: request.folder)
    }

    public func run(_ plan: MatrixPlan, events: @escaping Events = { _ in }, output: @escaping Output = { _, _, _ in })
        async -> MatrixRun
    {
        let started = Date.now
        let clock = ContinuousClock.now
        var finished: [Int: (MatrixMachineResult, [GuestOutputStream: KeptOutput])] = [:]
        await withTaskGroup(of: (Int, MatrixMachineResult, [GuestOutputStream: KeptOutput]).self) { group in
            var waiting = Array(plan.entries.indices)
            var running: [Int] = []
            while true {
                while !Task.isCancelled,
                    let next = plan.limits.next(
                        of: waiting.map { plan.entries[$0] }, besides: running.map { plan.entries[$0] })
                {
                    let index = waiting.remove(at: next)
                    running.append(index)
                    group.addTask {
                        let (result, kept) = await perform(plan.entries[index], in: plan.folder, events, output)
                        return (index, result, kept)
                    }
                }
                guard let (index, result, kept) = await group.next() else { break }
                running.removeAll { $0 == index }
                finished[index] = (result, kept)
                await events(.ended(result))
            }
        }
        var machines: [MatrixMachineResult] = []
        var kept: [String: [GuestOutputStream: KeptOutput]] = [:]
        for (index, entry) in plan.entries.enumerated() {
            if let (result, streams) = finished[index] {
                machines.append(result)
                kept[entry.machine] = streams
            } else {
                machines.append(
                    MatrixMachineResult(
                        machine: entry.machine, operatingSystem: entry.operatingSystem, outcome: .cancelled,
                        steps: MatrixSteps.notStarted(planned: RunStep.planned(for: entry.run), failure: nil)))
            }
        }
        let result = MatrixResult(
            outcome: MatrixResult.outcome(of: machines), started: started,
            elapsed: Milliseconds(ContinuousClock.now - clock), folder: plan.folder, machines: machines)
        return MatrixRun(result: result, kept: kept)
    }

    private func perform(
        _ entry: MatrixEntry, in folder: String, _ events: @escaping Events, _ output: @escaping Output
    ) async
        -> (MatrixMachineResult, [GuestOutputStream: KeptOutput])
    {
        let planned = RunStep.planned(for: entry.run)
        var result = MatrixMachineResult(
            machine: entry.machine, operatingSystem: entry.operatingSystem, outcome: .cancelled,
            steps: MatrixSteps.notStarted(planned: planned, failure: nil))
        guard !Task.isCancelled else { return (result, [:]) }
        let job: JobStatus
        do {
            job = try await jobs.startJob(.run(entry.run), media: nil)
        } catch {
            let failure = ServiceFailure(explanation: Explanation(error))
            result.outcome = Task.isCancelled ? .cancelled : .error
            result.failure = failure
            result.steps = MatrixSteps.notStarted(planned: planned, failure: failure)
            return (result, [:])
        }
        result.job = job.id
        result.started = job.createdAt
        await events(.started(machine: entry.machine, job: job.id))
        let (status, lost) = await follow(job, machine: entry.machine, events)
        var kept: [GuestOutputStream: KeptOutput] = [:]
        for stream in GuestOutputStream.allCases {
            let (streamed, end) = await read(stream, of: job.id, machine: entry.machine, output)
            kept[stream] = end
            result.output.append(
                MatrixStreamOutput(
                    stream: stream, bytes: streamed.bytes,
                    file: streamed.written ? MatrixPaths.output(stream, of: entry.machine, in: folder) : nil))
        }
        if case .run(let run) = status.result {
            result.exit = run.exit
            result.clone = run.clone
            result.copiedOut = run.copiedOut
        }
        result.elapsed = Milliseconds(Duration.seconds(max(0, status.updatedAt.timeIntervalSince(job.createdAt))))
        result.steps = MatrixSteps.results(of: status, planned: planned, exit: result.exit, endedAt: status.updatedAt)
        switch status.state {
        case .succeeded:
            result.outcome = result.steps.contains { $0.outcome != .passed } ? .failed : .passed
        case .failed:
            result.outcome = .error
            result.failure = status.failure
        case .cancelled:
            result.outcome = .cancelled
        case .running:
            // osmatesd could not be asked any more, or the run outlasted the wait after a cancel.
            result.outcome = Task.isCancelled ? .cancelled : .error
            result.failure = ServiceFailure(
                explanation: lost.map { Explanation($0) }
                    ?? Explanation(
                        problem: "\(entry.machine)'s run did not end within \(Int(timing.cancelWait / .seconds(1))) s "
                            + "of its cancel; osmatesd still deletes its clone when it does."))
        }
        return (result, kept)
    }

    // Unstructured, so that a cancel of the matrix still follows the run until it deleted its clone.
    private func follow(_ job: JobStatus, machine: String, _ events: @escaping Events) async
        -> (JobStatus, (any Error)?)
    {
        let (jobs, timing) = (jobs, timing)
        let cancelled = CancelTime()
        let follower = Task {
            var last = job
            var step: RunStep?
            while true {
                do {
                    last = try await jobs.job(job.id, waiting: timing.poll)
                } catch {
                    return (last, Optional<any Error>.some(error))
                }
                if let now = last.steps?.last?.step, now != step {
                    step = now
                    await events(.step(machine: machine, now))
                }
                if last.state.isFinal { return (last, nil) }
                if let since = cancelled.instant.withLock({ $0 }), ContinuousClock.now - since > timing.cancelWait {
                    return (last, nil)
                }
            }
        }
        return await withTaskCancellationHandler {
            await follower.value
        } onCancel: {
            cancelled.instant.withLock { $0 = .now }
            Task {
                await events(.cancelling(machine: machine))
                try? await jobs.cancelJob(job.id)
            }
        }
    }

    private final class CancelTime: Sendable {
        let instant = Mutex<ContinuousClock.Instant?>(nil)
    }

    private struct Streamed {
        var bytes: UInt64 = 0
        var written = true
    }

    // The whole stream, which the job keeps after its end; what cannot be read is what the report says it has.
    private func read(_ stream: GuestOutputStream, of job: JobID, machine: String, _ output: Output) async
        -> (Streamed, KeptOutput)
    {
        var streamed = Streamed()
        var kept = KeptOutput()
        while true {
            let chunk: GuestOutputChunk
            do {
                chunk = try await jobs.jobOutput(
                    job, stream: stream, at: streamed.bytes, length: GuestProcessLimits.maximumChunk, waiting: .zero)
            } catch {
                return (streamed, kept)
            }
            if !chunk.data.isEmpty {
                kept.append(chunk.data)
                streamed.bytes += UInt64(chunk.data.count)
                if streamed.written {
                    do {
                        try await output(machine, stream, chunk.data)
                    } catch {
                        streamed.written = false
                    }
                }
            }
            if chunk.isEnd || chunk.data.isEmpty { return (streamed, kept) }
        }
    }
}
