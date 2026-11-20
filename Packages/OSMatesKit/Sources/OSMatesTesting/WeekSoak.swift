import Foundation
import OSMatesDomain

// The clone and the Mac the week's soak drives (ADR-0211).
public protocol WeekSoakMachine: AnyObject {
    func read() async -> WeekSoakPlan.Reading
    func events(after sequence: UInt64) async -> [VirtualMachineEvent]
    // A failed check is a finding of the result; a throw is the soak's own step failing, which ends the run.
    func perform(_ step: WeekSoakPlan.Step, round: Int) async throws -> WeekSoakPlan.StepResult
    func host() -> WeekSoakPlan.HostReading
    // Puts back what a cut in `step` left, such as a machine it paused.
    func recovers(after step: WeekSoakPlan.Step) async throws
}

public protocol WeekSoakClock: AnyObject {
    var now: Date { get }
    func sleep(until date: Date) async throws
}

// Used from one task alone.
public final class WeekSoak {
    public typealias Plan = WeekSoakPlan

    // The Mac's room or memory: the run stops as the host's, not as a failure.
    public struct Interrupted: Error, CustomStringConvertible {
        public var description: String

        public init(description: String) {
            self.description = description
        }
    }

    // The machine went down: no worker, or a guest whose agent stayed silent.
    public struct Ended: Error, CustomStringConvertible {
        public var check: Plan.Check
        public var description: String

        public init(check: Plan.Check, description: String) {
            self.check = check
            self.description = description
        }
    }

    public private(set) var checkpoint: Plan.Checkpoint
    let machine: any WeekSoakMachine
    let clock: any WeekSoakClock
    let save: (Plan.Checkpoint) throws -> Void
    let log: (String) -> Void

    public init(
        checkpoint: Plan.Checkpoint, machine: any WeekSoakMachine, clock: any WeekSoakClock,
        save: @escaping (Plan.Checkpoint) throws -> Void, log: @escaping (String) -> Void = { print($0) }
    ) {
        self.checkpoint = checkpoint
        self.machine = machine
        self.clock = clock
        self.save = save
        self.log = log
    }

    var report: Plan.Report {
        get { checkpoint.report }
        set { checkpoint.report = newValue }
    }

    // A cancellation, as by the test's time limit, leaves the checkpoint for the next run.
    public func run() async throws {
        let hours = report.hours
        if let done = checkpoint.tick, done >= Plan.lastTick(hours: hours) { return }
        do {
            if let step = checkpoint.step {
                try await machine.recovers(after: step)
                checkpoint.step = nil
                try write()
            }
            while true {
                let elapsed = clock.now.timeIntervalSince(report.started)
                let tick = Plan.nextTick(after: checkpoint.tick, elapsed: elapsed, hours: hours)
                let skipped = tick - (checkpoint.tick.map { $0 + 1 } ?? 0)
                if skipped > 0 {
                    report.counts.skippedTicks += skipped
                    note(tick, "\(skipped) ticks were missed, from a cut or a held process")
                }
                try await clock.sleep(until: report.started.addingTimeInterval(Double(tick) * Plan.tickSeconds))
                try await performs(tick)
                if tick >= Plan.lastTick(hours: hours) { break }
            }
        } catch let interrupted as Interrupted {
            report.interrupted = interrupted.description
            log("Week soak: interrupted: \(interrupted).")
        } catch let error where error is CancellationError || Task.isCancelled {
            log("Week soak \(report.run): cut at tick \(checkpoint.tick.map(String.init) ?? "none").")
            throw error
        } catch let ended as Ended {
            report.findings.append(Plan.Finding(ended.check, ended.description))
            log("Week soak: ended: \(ended).")
        } catch {
            report.findings.append(Plan.Finding(.host, "the soak's step failed: \(error)"))
            log("Week soak: ended: \(error).")
        }
    }

    func performs(_ tick: Int) async throws {
        let now = clock.now
        let host = machine.host()
        try checksTheHost(host, at: now)
        let reading = await machine.read()
        if reading.state == .paused {
            try paused(reading.pauseReason, at: tick)
            return
        }
        if let state = reading.state, state.isFinal {
            throw Ended(check: .worker, description: "\(report.machine) is \(state.rawValue)")
        }
        let judged = Plan.judge(
            reading, expectedWorker: checkpoint.worker, expectedDaemon: checkpoint.daemon, after: report.samples)
        record(tick, judged.findings, notes: judged.notes)
        report.counts.workerRestarts += judged.workerChanged ? 1 : 0
        report.counts.stalls += judged.stalled ? 1 : 0
        report.daemonRestarts.unplanned += judged.daemonChanged ? 1 : 0
        checkpoint.worker = reading.worker ?? checkpoint.worker
        checkpoint.daemon = reading.daemon ?? checkpoint.daemon
        report.memoryBudget = report.memoryBudget ?? reading.memory?.budget.bytes
        report.samples.append(Plan.Sample(tick: tick, at: now, reading: reading, host: host))
        await readsTheEvents(tick)

        for step in Plan.steps(at: tick, hours: report.hours, silent: checkpoint.silentSince != nil) {
            checkpoint.step = step
            try write()
            let result = try await machine.perform(step, round: Plan.round(of: tick) ?? 0)
            checkpoint.step = nil
            try apply(result, at: tick)
        }
        checkpoint.tick = tick
        try write()
        if let hour = Plan.round(of: tick), let found = report.rounds.first(where: { $0.index == hour }) {
            log(
                "Week soak hour \(hour): "
                    + (found.findings.isEmpty
                        ? "passed" : "failed: \(found.findings.map(\.description).joined(separator: "; "))")
                    + (reading.memory.map { "; worker \(MachineMemory.spoken($0.footprint))" } ?? ""))
        }
    }

    // Only the volume's room is the host's; the Mac's sleep holds the tick, and any other pause ends the run.
    func paused(_ reason: PauseReason?, at tick: Int) throws {
        let why = "\(report.machine) is paused: \(reason?.cause ?? "vm info names no reason")"
        switch reason {
        case .volumeFull, .volumeLow:
            throw Interrupted(description: why)
        case .hostAsleep:
            note(tick, "\(why); the next tick reads it again")
            checkpoint.tick = tick
            try write()
        case .person, .tpmStateUnsaved, nil:
            throw Ended(check: .pause, description: why)
        }
    }

    func checksTheHost(_ host: Plan.HostReading, at now: Date) throws {
        if let free = host.free, free < Plan.interruptBelowBytes {
            throw Interrupted(description: "the library's volume has \(free / 1_000_000_000) GB free")
        }
        if host.pressure == .critical {
            let since = checkpoint.criticalSince ?? now
            checkpoint.criticalSince = since
            if now.timeIntervalSince(since) >= Plan.Bounds.pressure {
                throw Interrupted(
                    description:
                        "the Mac's memory pressure has been critical for \(Int(now.timeIntervalSince(since) / 60)) minutes"
                )
            }
        } else {
            checkpoint.criticalSince = nil
        }
    }

    func readsTheEvents(_ tick: Int) async {
        let events = await machine.events(after: checkpoint.eventMark)
        let judged = Plan.judgeEvents(events, pauses: checkpoint.pauses)
        record(tick, judged.findings, notes: judged.notes)
        report.counts.overBudget += judged.overBudget
        report.counts.guestRestarts += judged.guestRestarts
        report.counts.stalls += judged.stalls
        checkpoint.eventMark =
            events.map(\.sequence).max().map { max($0, checkpoint.eventMark) } ?? checkpoint.eventMark
    }

    func apply(_ result: Plan.StepResult, at tick: Int) throws {
        let now = clock.now
        record(tick, result.findings, notes: result.notes)
        if let seconds = result.seconds, let hour = Plan.hour(of: tick) {
            let index = report.hour(hour, at: now)
            report.rounds[index].steps[result.step.rawValue] = seconds
        }
        report.counts.stalls += result.findings.count { $0.check == .stall }
        switch result.step {
        case .exec:
            if result.answered {
                checkpoint.silentSince = nil
            } else {
                let since = checkpoint.silentSince ?? now
                checkpoint.silentSince = since
                if now.timeIntervalSince(since) >= Plan.Bounds.silence {
                    throw Ended(
                        check: .agent,
                        description:
                            "the guest's agent has not answered for \(Int(now.timeIntervalSince(since) / 60)) minutes")
                }
            }
        case .daemonRestart:
            report.daemonRestarts.planned += 1
            checkpoint.daemon = result.daemon ?? checkpoint.daemon
        case .pause:
            if let paused = result.paused {
                checkpoint.pauses = checkpoint.pauses.filter { now.timeIntervalSince($0.end) < 3600 } + [paused]
            }
        case .copy, .share, .fetch, .resize, .end:
            break
        }
    }

    func record(_ tick: Int, _ findings: [Plan.Finding], notes: [String]) {
        guard !findings.isEmpty || !notes.isEmpty else { return }
        guard let hour = Plan.hour(of: tick) else {
            report.findings += findings.map { Plan.Finding($0.check, "at the start: \($0.detail)") }
            return
        }
        let index = report.hour(hour, at: clock.now)
        report.rounds[index].findings += findings
        report.rounds[index].notes += notes
    }

    func note(_ tick: Int, _ text: String) {
        record(max(tick, 1), [], notes: [text])
    }

    func write() throws {
        checkpoint.written = clock.now
        try save(checkpoint)
    }

    // A finished checkpoint is never taken by a later run.
    public func finish() throws -> Plan.Report {
        report.conclude(at: clock.now)
        checkpoint.finished = true
        try write()
        return report
    }
}
