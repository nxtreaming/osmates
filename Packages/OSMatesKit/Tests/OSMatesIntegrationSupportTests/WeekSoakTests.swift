import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import Testing

// The week's soak's loop on a scripted clone and clock (ADR-0211).
struct WeekSoakTests {
    typealias Plan = WeekSoakPlan

    final class Saved {
        var checkpoint: Plan.Checkpoint?
        var writes = 0
    }

    static func soak(
        _ machine: FakeWeekSoakMachine, hours: Int = 168, checkpoint: Plan.Checkpoint? = nil, saved: Saved = Saved()
    ) -> WeekSoak {
        let start =
            checkpoint
            ?? Plan.Checkpoint(report: WeekSoakPlanTests.report(hours: hours), hostSession: "boot-1")
        return WeekSoak(
            checkpoint: start, machine: machine, clock: machine.clock,
            save: {
                saved.checkpoint = $0
                saved.writes += 1
            }, log: { _ in })
    }

    static func machine(footprint: @escaping (Int) -> UInt64 = { _ in Plan.guestMemory + (300 << 20) })
        -> FakeWeekSoakMachine
    {
        FakeWeekSoakMachine(clock: FakeWeekSoakClock(started: WeekSoakPlanTests.start), footprint: footprint)
    }

    @Test(.timeLimit(.minutes(1))) func runsAWeekOnOneWorker() async throws {
        let machine = Self.machine()
        let soak = Self.soak(machine)
        try await soak.run()
        let report = try soak.finish()
        #expect(report.samples.count == 2017)
        #expect(Set(zip(report.samples, report.samples.dropFirst()).map { $1.at.timeIntervalSince($0.at) }) == [300])
        #expect(report.rounds.count == 168)
        #expect(
            report.rounds.allSatisfy {
                Set($0.steps.keys).isSuperset(of: ["copy", "share", "fetch", "resize", "pause"])
            })
        #expect(machine.performed.count { $0.step == .exec } == 673)
        #expect(report.daemonRestarts == ReleaseSoakPlan.DaemonRestarts(planned: 7, unplanned: 0))
        #expect(machine.performed.last?.step == .end)
        #expect(report.allFindings.isEmpty, "\(report.allFindings)")
        #expect(report.result == .passed)
        #expect(report.partial == false)
        #expect(report.growth?.bytes == 0)
        #expect(soak.checkpoint.finished)
        #expect(report.memoryBudget == machine.budget.bytes)
    }

    @Test(.timeLimit(.minutes(1))) func failsAWorkerThatGrows() async throws {
        // 100 MiB over the week, about 50 KiB a read.
        let machine = Self.machine { Plan.guestMemory + (300 << 20) + UInt64($0) * (100 << 20) / 2016 }
        let soak = Self.soak(machine)
        try await soak.run()
        let report = try soak.finish()
        #expect(report.allFindings.map(\.check) == [.growth])
        #expect(report.result == .failed)
        #expect(report.growth?.isOverBound == true)
    }

    @Test(.timeLimit(.minutes(1))) func failsOnMemoryOverBudget() async throws {
        let machine = Self.machine()
        let over = MachineMemory(
            footprint: machine.budget.bytes + 1, peak: machine.budget.bytes + 1, budget: machine.budget,
            isOverBudget: true)
        machine.events[50] = [.memoryOverBudget(over)]
        let soak = Self.soak(machine, hours: 24)
        try await soak.run()
        let report = try soak.finish()
        #expect(report.counts.overBudget == 1)
        #expect(report.rounds.first { $0.index == 5 }?.findings.map(\.check) == [.memory])
        #expect(report.result == .failed)
    }

    @Test(.timeLimit(.minutes(1))) func countsWhatDidNotStayUp() async throws {
        let machine = Self.machine()
        machine.changes[30] = { $0.daemon = 77 }
        machine.changes[60] = { $0.worker = 222 }
        machine.events[90] = [.restarted(inARow: nil)]
        machine.silentTicks = [99]
        let soak = Self.soak(machine, hours: 24)
        try await soak.run()
        let report = try soak.finish()
        #expect(report.daemonRestarts.unplanned == 1)
        #expect(report.daemonRestarts.planned == 1)
        #expect(report.counts.workerRestarts == 1)
        #expect(report.counts.guestRestarts == 1)
        #expect(report.counts.stalls == 1)
        #expect(
            Set(report.allFindings.map(\.check)) == [.daemon, .worker, .restarted, .stall], "\(report.allFindings)")
        #expect(report.result == .failed)
        #expect(report.partial == true)
    }

    @Test(.timeLimit(.minutes(1))) func endsWhenTheAgentStaysSilent() async throws {
        let machine = Self.machine()
        machine.silentTicks = Set(30...40)
        let soak = Self.soak(machine, hours: 24)
        try await soak.run()
        let report = try soak.finish()
        #expect(soak.checkpoint.tick == 32)
        #expect(report.findings.last?.check == .agent)
        #expect(report.findings.last?.detail.contains("has not answered for 15 minutes") == true, "\(report.findings)")
        #expect(report.result == .failed)
    }

    @Test(.timeLimit(.minutes(1))) func stopsCleanlyBelowTheFloor() async throws {
        let machine = Self.machine()
        machine.changes[100] = { $0.hostReading.free = 9_000_000_000 }
        let soak = Self.soak(machine, hours: 24)
        try await soak.run()
        let report = try soak.finish()
        #expect(soak.checkpoint.tick == 99)
        #expect(report.interrupted == "the library's volume has 9 GB free")
        #expect(report.result == .interrupted)
    }

    @Test(.timeLimit(.minutes(1))) func stopsUnderLastingMemoryPressure() async throws {
        let machine = Self.machine()
        machine.changes[10] = { $0.hostReading.pressure = .critical }
        let soak = Self.soak(machine, hours: 24)
        try await soak.run()
        let report = try soak.finish()
        #expect(soak.checkpoint.tick == 11, "critical for 10 minutes at the third read")
        #expect(report.interrupted?.contains("critical for 10 minutes") == true)
        #expect(report.result == .interrupted)
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            PauseReason.volumeFull(path: "/Volumes/Library"),
            .volumeLow(path: "/Volumes/Library", resumesAt: 20_000_000_000),
        ])
    func stopsForAPauseForTheVolumesRoom(_ reason: PauseReason) async throws {
        let machine = Self.machine()
        machine.changes[40] = {
            $0.state = .paused
            $0.pauseReason = reason
        }
        let soak = Self.soak(machine, hours: 24)
        try await soak.run()
        let report = try soak.finish()
        #expect(soak.checkpoint.tick == 39)
        #expect(report.interrupted == "it-week-abc123 is paused: \(reason.cause)")
        #expect(report.allFindings.isEmpty, "\(report.allFindings)")
        #expect(report.result == .interrupted)
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [PauseReason.person, .tpmStateUnsaved(path: "/Volumes/Library/tpm", reason: "the write failed")])
    func endsOnAnyOtherPause(_ reason: PauseReason) async throws {
        let machine = Self.machine()
        machine.changes[40] = {
            $0.state = .paused
            $0.pauseReason = reason
        }
        let soak = Self.soak(machine, hours: 24)
        try await soak.run()
        let report = try soak.finish()
        #expect(soak.checkpoint.tick == 39)
        #expect(report.findings == [Plan.Finding(.pause, "it-week-abc123 is paused: \(reason.cause)")])
        #expect(report.interrupted == nil)
        #expect(report.result == .failed)
    }

    @Test(.timeLimit(.minutes(1))) func readsAgainAfterTheMacSlept() async throws {
        let machine = Self.machine()
        machine.changes[40] = {
            $0.state = .paused
            $0.pauseReason = .hostAsleep
        }
        machine.changes[41] = {
            $0.state = .running
            $0.pauseReason = nil
        }
        let soak = Self.soak(machine, hours: 24)
        try await soak.run()
        let report = try soak.finish()
        #expect(report.samples.count == 288)
        #expect(!report.samples.contains { $0.tick == 40 })
        #expect(
            report.rounds.first { $0.index == 4 }?.notes
                == ["it-week-abc123 is paused: the Mac is asleep; the next tick reads it again"])
        #expect(report.allFindings.isEmpty, "\(report.allFindings)")
        #expect(report.result == .passed)
    }

    @Test(.timeLimit(.minutes(1))) func goesOnAfterACut() async throws {
        let machine = Self.machine()
        machine.cut = (24, .pause)
        let saved = Saved()
        await #expect(throws: CancellationError.self) { try await Self.soak(machine, hours: 24, saved: saved).run() }
        let cut = try #require(saved.checkpoint)
        #expect(cut.tick == 23)
        #expect(cut.step == .pause)
        machine.clock.advance(by: 1800)
        let resumed = Plan.resumed(
            cut, asked: WeekSoakPlanTests.asked, hostSession: "boot-1", panics: [], at: machine.clock.now)
        let soak = Self.soak(machine, checkpoint: resumed, saved: saved)
        try await soak.run()
        let report = try soak.finish()
        #expect(machine.recovered == [.pause])
        #expect(report.resumes.map(\.cause) == [.processEnded])
        #expect(report.counts.skippedTicks == 6)
        #expect(report.allFindings.isEmpty, "\(report.allFindings)")
        #expect(report.result == .passed)
        #expect(report.segments.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func goesOnAfterTheMacRestarts() async throws {
        let machine = Self.machine()
        machine.cut = (600, .exec)
        let saved = Saved()
        await #expect(throws: CancellationError.self) { try await Self.soak(machine, saved: saved).run() }
        let cut = try #require(saved.checkpoint)
        machine.restartsTheMac()
        machine.clock.advance(by: 600)
        let resumed = Plan.resumed(
            cut, asked: WeekSoakPlanTests.asked, hostSession: "boot-2", panics: [], at: machine.clock.now)
        let soak = Self.soak(machine, checkpoint: resumed, saved: saved)
        try await soak.run()
        let report = try soak.finish()
        #expect(report.resumes.map(\.cause) == [.hostRestarted])
        #expect(report.allFindings.isEmpty, "a new worker after the Mac restarted is no finding: \(report.allFindings)")
        #expect(report.segments.map(\.worker) == [100, 1100])
        #expect(report.growth?.worker == 1100)
        #expect(report.result == .passed)
        #expect(report.partial == true, "no worker ran the whole week")
    }

    @Test(.timeLimit(.minutes(1))) func aFinishedRunDoesNothingMore() async throws {
        let machine = Self.machine()
        let saved = Saved()
        let soak = Self.soak(machine, hours: 1, saved: saved)
        try await soak.run()
        let done = machine.performed.count
        let last: Plan.Checkpoint = try #require(saved.checkpoint)
        #expect(last.tick == 12)
        let again = Self.soak(machine, checkpoint: last, saved: saved)
        try await again.run()
        #expect(machine.performed.count == done)
    }

    @Test(.timeLimit(.minutes(1))) func keepsTheStartsFindingsApart() async throws {
        let machine = Self.machine()
        machine.failing[1] = [.copy: Plan.Finding(.copy, "the copy came back changed")]
        machine.changes[0] = { $0.daemon = nil }
        let soak = Self.soak(machine, hours: 1)
        try await soak.run()
        let report = try soak.finish()
        #expect(report.rounds.first?.findings == [Plan.Finding(.copy, "the copy came back changed")])
        #expect(report.findings.isEmpty)
        #expect(report.junit.suites.first?.failures == 1)
    }
}
