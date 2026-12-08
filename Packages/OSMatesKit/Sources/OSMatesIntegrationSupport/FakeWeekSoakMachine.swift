import Foundation
import OSMatesDomain

// A scripted clone for the week's soak (ADR-0211); each step moves the fake clock by its seconds.
public final class FakeWeekSoakMachine: WeekSoakMachine {
    public typealias Plan = WeekSoakPlan

    public let clock: FakeWeekSoakClock
    public let budget: MemoryBudget
    public var worker: Int32? = 100
    public var daemon: Int32? = 50
    public var state: VirtualMachineState? = .running
    public var pauseReason: PauseReason?
    // The worker's footprint at the nth read, from 0; the peak follows the largest.
    public var footprint: (Int) -> UInt64
    public var hostReading = Plan.HostReading(free: 200_000_000_000)
    // Events the next read of them returns, by the tick they come at.
    public var events: [Int: [VirtualMachineEvent.Kind]] = [:]
    // Steps of a round that find something, by the round.
    public var failing: [Int: [Plan.Step: Plan.Finding]] = [:]
    // What changes as a tick starts, such as osmatesd's process or the Mac's room.
    public var changes: [Int: (FakeWeekSoakMachine) -> Void] = [:]
    // exec at these ticks gets no answer.
    public var silentTicks: Set<Int> = []
    // The run is cut as this step of this tick starts.
    public var cut: (tick: Int, step: Plan.Step)?
    public private(set) var reads = 0
    public private(set) var performed: [(tick: Int, step: Plan.Step)] = []
    public private(set) var recovered: [Plan.Step] = []
    private var peak: UInt64 = 0
    private var sequence: UInt64 = 0
    private var pending: [VirtualMachineEvent] = []

    public init(
        clock: FakeWeekSoakClock, guestMemory: UInt64 = WeekSoakPlan.guestMemory,
        footprint: @escaping (Int) -> UInt64 = { _ in WeekSoakPlan.guestMemory + (300 << 20) }
    ) {
        self.clock = clock
        budget = MemoryBudget(
            for: VirtualMachineSpec(
                name: "it-week", cpuCount: 4, memorySize: guestMemory,
                boot: .firmware(FirmwareBoot(code: URL(filePath: "/code.fd"), variables: URL(filePath: "/vars.fd")))))
        self.footprint = footprint
    }

    var tick: Int {
        Int((clock.now.timeIntervalSince(clock.started) / Plan.tickSeconds).rounded(.down))
    }

    public func read() async -> Plan.Reading {
        defer { reads += 1 }
        for kind in events.removeValue(forKey: tick) ?? [] {
            sequence += 1
            pending.append(
                VirtualMachineEvent(
                    sequence: sequence, machine: VirtualMachineID(), name: "it-week", date: clock.now, kind: kind))
        }
        guard let worker else {
            return Plan.Reading(
                worker: nil, memory: nil, state: state, pauseReason: pauseReason, daemon: daemon, seconds: 0.2)
        }
        let now = footprint(reads)
        peak = max(peak, now)
        let memory = MachineMemory(footprint: now, peak: peak, budget: budget, isOverBudget: now > budget.bytes)
        return Plan.Reading(
            worker: worker, memory: memory, state: state, pauseReason: pauseReason, daemon: daemon, seconds: 0.2,
            disk: 1 << 30)
    }

    public func events(after sequence: UInt64) async -> [VirtualMachineEvent] {
        pending.filter { $0.sequence > sequence }
    }

    public func perform(_ step: Plan.Step, round: Int) async throws -> Plan.StepResult {
        let tick = tick
        if let cut, cut.tick == tick, cut.step == step {
            self.cut = nil
            throw CancellationError()
        }
        performed.append((tick, step))
        clock.advance(by: 1)
        var result = Plan.StepResult(step, seconds: 1)
        if let finding = failing[round]?[step] {
            result.findings.append(finding)
        }
        switch step {
        case .exec where silentTicks.contains(tick):
            result.answered = false
            result.findings.append(Plan.Finding(.stall, "the agent did not answer within 60 s"))
        case .daemonRestart:
            daemon = (daemon ?? 0) + 1
            result.daemon = daemon
        case .pause:
            result.paused = DateInterval(start: clock.now.addingTimeInterval(-1), end: clock.now)
        default:
            break
        }
        return result
    }

    // A tick reads the host first.
    public func host() -> Plan.HostReading {
        changes.removeValue(forKey: tick)?(self)
        return hostReading
    }

    public func recovers(after step: Plan.Step) async throws {
        recovered.append(step)
    }

    // A restart of the Mac: a new worker and osmatesd for the clone it starts again.
    public func restartsTheMac() {
        worker = (worker ?? 100) + 1000
        daemon = (daemon ?? 50) + 1000
        peak = 0
    }
}

public final class FakeWeekSoakClock: WeekSoakClock {
    public let started: Date
    public private(set) var now: Date

    public init(started: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        self.started = started
        now = started
    }

    public func sleep(until date: Date) async throws {
        try Task.checkCancellation()
        now = max(now, date)
    }

    public func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}
