import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import Testing

// The week's soak's schedule, judgements, series, resume and report, apart from any machine (ADR-0211).
struct WeekSoakPlanTests {
    typealias Plan = WeekSoakPlan

    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let budget = MemoryBudget(
        for: VirtualMachineSpec(
            name: "it-week", cpuCount: 4, memorySize: Plan.guestMemory,
            boot: .firmware(FirmwareBoot(code: URL(filePath: "/code.fd"), variables: URL(filePath: "/vars.fd")))))

    static func memory(footprint: UInt64 = Plan.guestMemory + (300 << 20), peak: UInt64? = nil) -> MachineMemory {
        MachineMemory(
            footprint: footprint, peak: peak ?? footprint, budget: budget, isOverBudget: footprint > budget.bytes)
    }

    static func reading(
        worker: Int32? = 100, memory: MachineMemory? = memory(), daemon: Int32? = 50, seconds: Double? = 0.3
    ) -> Plan.Reading {
        Plan.Reading(worker: worker, memory: memory, state: .running, daemon: daemon, seconds: seconds)
    }

    static func sample(_ tick: Int, worker: Int32? = 100, footprint: UInt64, peak: UInt64? = nil) -> Plan.Sample {
        Plan.Sample(
            tick: tick, at: start.addingTimeInterval(Double(tick) * Plan.tickSeconds),
            reading: reading(worker: worker, memory: memory(footprint: footprint, peak: peak)),
            host: Plan.HostReading(free: 100_000_000_000))
    }

    @Test func readsTheLength() throws {
        #expect(try Plan.hours(nil) == 168)
        #expect(try Plan.hours(" ") == 168)
        #expect(try Plan.hours("2") == 2)
        #expect(throws: Plan.LengthError(text: "0")) { try Plan.hours("0") }
        #expect(throws: Plan.LengthError(text: "a week")) { try Plan.hours("a week") }
        #expect(throws: Plan.LengthError(text: "337")) { try Plan.hours("337") }
    }

    @Test func schedulesAWeek() {
        let last = Plan.lastTick(hours: 168)
        #expect(last == 2016)
        #expect(Plan.steps(at: 0, hours: 168) == [.exec])
        #expect(Plan.steps(at: 1, hours: 168).isEmpty)
        #expect(Plan.steps(at: 1, hours: 168, silent: true) == [.exec])
        #expect(Plan.steps(at: 12, hours: 168) == [.exec, .copy, .share, .fetch, .resize, .pause])
        #expect(Plan.steps(at: 144, hours: 168) == [.exec, .copy, .share, .fetch, .resize, .pause, .daemonRestart])
        #expect(Plan.steps(at: last, hours: 168).last == .end)
        let all = (0...last).flatMap { Plan.steps(at: $0, hours: 168) }
        #expect(all.count { $0 == .exec } == 673)
        #expect(all.count { $0 == .pause } == 168)
        #expect(all.count { $0 == .daemonRestart } == 7)
        #expect(all.count { $0 == .end } == 1)
        #expect(Plan.round(of: 0) == nil)
        #expect(Plan.round(of: 24) == 2)
        #expect(Plan.hour(of: 1) == 1)
        #expect(Plan.hour(of: 12) == 1)
        #expect(Plan.hour(of: 13) == 2)
        #expect(Plan.day(ofHour: 24) == 1)
        #expect(Plan.day(ofHour: 25) == 2)
        #expect(Plan.displaySize(round: 1) != Plan.displaySize(round: 2))
        #expect(Plan.displaySizes.allSatisfy { $0.width % 8 == 0 })
    }

    @Test func takesTheTickDueNow() {
        #expect(Plan.nextTick(after: nil, elapsed: 0, hours: 168) == 0)
        #expect(Plan.nextTick(after: 5, elapsed: 1500, hours: 168) == 6, "never a tick done")
        #expect(Plan.nextTick(after: 5, elapsed: 3 * 3600 + 10, hours: 168) == 36, "missed ticks are skipped")
        #expect(Plan.nextTick(after: 10, elapsed: 200 * 3600, hours: 168) == 2016, "the last tick at most")
    }

    @Test func judgesStalls() {
        #expect(Plan.judge(Self.reading(), expectedWorker: 100, expectedDaemon: 50, after: []).findings.isEmpty)
        let slow = Plan.judge(Self.reading(seconds: 31), expectedWorker: 100, expectedDaemon: 50, after: [])
        #expect(slow.findings.map(\.check) == [.stall])
        #expect(slow.stalled)
        let silent = Plan.judge(
            Self.reading(worker: nil, memory: nil, seconds: nil), expectedWorker: 100, expectedDaemon: 50, after: [])
        #expect(silent.findings.map(\.check) == [.stall], "no answer is not a gone worker")
    }

    @Test func judgesRestartsOfTheWorkerAndOsmatesd() {
        let worker = Plan.judge(Self.reading(worker: 101), expectedWorker: 100, expectedDaemon: 50, after: [])
        #expect(worker.findings == [Plan.Finding(.worker, "worker 100 became 101")])
        #expect(worker.workerChanged)
        let gone = Plan.judge(Self.reading(worker: nil), expectedWorker: 100, expectedDaemon: 50, after: [])
        #expect(gone.findings.map(\.check) == [.worker])
        let first = Plan.judge(
            Self.reading(worker: 101, daemon: 70), expectedWorker: nil, expectedDaemon: nil, after: [])
        #expect(first.findings.isEmpty, "the first read and the first after the Mac restarted")
        let daemon = Plan.judge(Self.reading(daemon: 51), expectedWorker: 100, expectedDaemon: 50, after: [])
        #expect(daemon.findings == [Plan.Finding(.daemon, "osmatesd 50 became 51 on its own")])
        #expect(daemon.daemonChanged)
    }

    @Test func judgesTheBudgetOnceAWorker() throws {
        let over = Self.memory(footprint: Self.budget.bytes - 1, peak: Self.budget.bytes + 1)
        let finding = try #require(Plan.judgeMemory(over, worker: 100, after: []))
        #expect(finding.check == .memory)
        #expect(finding.detail.contains("passed its \(MachineMemory.spoken(Self.budget.bytes)) budget"), "\(finding)")
        let failed = Self.sample(3, footprint: Self.budget.bytes - 1, peak: Self.budget.bytes + 1)
        #expect(Plan.judgeMemory(over, worker: 100, after: [failed]) == nil)
        #expect(Plan.judgeMemory(over, worker: 200, after: [failed])?.check == .memory, "a new worker")
        #expect(Plan.judgeMemory(Self.memory(), worker: 100, after: []) == nil)
        #expect(Plan.judgeMemory(nil, worker: 100, after: []) == nil)
    }

    static func event(_ kind: VirtualMachineEvent.Kind, at seconds: TimeInterval = 0, _ sequence: UInt64 = 1)
        -> VirtualMachineEvent
    {
        VirtualMachineEvent(
            sequence: sequence, machine: VirtualMachineID(), name: "it-week", date: start.addingTimeInterval(seconds),
            kind: kind)
    }

    @Test func judgesTheEvents() {
        let over = Plan.judgeEvents([Self.event(.memoryOverBudget(Self.memory(footprint: Self.budget.bytes + 1)))])
        #expect(over.findings.map(\.check) == [.memory])
        #expect(over.findings.first?.detail.contains("memoryOverBudget") == true)
        #expect(over.overBudget == 1)
        let within = Plan.judgeEvents([Self.event(.memoryWithinBudget(Self.memory()))])
        #expect(within.findings.isEmpty)
        #expect(within.notes.count == 1)
        let restarts = Plan.judgeEvents([
            Self.event(.restarted(inARow: nil)), Self.event(.watchdogRestarting(count: 1)),
        ])
        #expect(restarts.findings.map(\.check) == [.restarted, .restarted])
        #expect(restarts.guestRestarts == 2)
        let pause = DateInterval(start: Self.start, duration: 90)
        let lost = Plan.judgeEvents(
            [Self.event(.agentLost, at: 30), Self.event(.guestUnresponsive, at: 600)], pauses: [pause])
        #expect(lost.findings.map(\.check) == [.stall], "the run's own pause leaves the agent silent")
        #expect(lost.stalls == 1)
        #expect(
            Plan.judgeEvents([Self.event(.state(.failed, detail: "the engine stopped"))]).findings.map(\.check) == [
                .worker
            ])
        #expect(
            Plan.judgeEvents([Self.event(.state(.paused, detail: nil)), Self.event(.loginScreen)]).findings.isEmpty)
    }

    // The footprint rises `rise` bytes from the first read to the last, with the hourly round's short peaks.
    static func week(rise: UInt64, hours: Int = 168, workerFrom: [Int: Int32] = [:]) -> [Plan.Sample] {
        let last = Plan.lastTick(hours: hours)
        var worker: Int32 = 100
        return (0...last).map { tick in
            worker = workerFrom[tick] ?? worker
            let base = Plan.guestMemory + (300 << 20) + rise * UInt64(tick) / UInt64(last)
            let spike: UInt64 = tick % Plan.roundTicks == 0 ? 200 << 20 : 0
            return sample(tick, worker: worker, footprint: base + spike)
        }
    }

    @Test func boundsTheGrowth() throws {
        let flat = try #require(Plan.growth(of: Self.week(rise: 0), hours: 168))
        #expect(flat.bytes == 0, "the hourly peaks are under the median")
        #expect(flat.window == 24 * 3600)
        #expect(flat.firstSamples == 289)
        #expect(Plan.judgeGrowth(flat) == nil)
        let slow = try #require(Plan.growth(of: Self.week(rise: 70 << 20), hours: 168))
        #expect(!slow.isOverBound, "70 MiB over the week is 60 MiB from the first day's middle to the last's")
        let leak = try #require(Plan.growth(of: Self.week(rise: 100 << 20), hours: 168))
        #expect(leak.isOverBound)
        let finding = try #require(Plan.judgeGrowth(leak))
        #expect(finding.check == .growth)
        #expect(finding.detail.contains("from the first 24 hours to the last"), "\(finding)")
    }

    @Test func judgesTheGrowthOfTheLongestWorker() throws {
        let restarted = Self.week(rise: 100 << 20, workerFrom: [600: 900])
        let growth = try #require(Plan.growth(of: restarted, hours: 168))
        #expect(growth.worker == 900)
        #expect(Plan.segments(of: restarted).map(\.worker) == [100, 900])
        #expect(!Plan.coversTheLength(restarted, hours: 168))
        #expect(Plan.coversTheLength(Self.week(rise: 0), hours: 168))
        let short = Self.week(rise: 0, hours: 7, workerFrom: [18: 101, 36: 102, 54: 103, 72: 104])
        #expect(Plan.growth(of: short, hours: 7) == nil, "no worker lived two windows of an hour")
        #expect(Plan.median([3, 1, 2, 4]) == 2)
        #expect(Plan.median([]) == nil)
    }

    static func checkpoint(hours: Int = 168, session: String = "boot-1") -> Plan.Checkpoint {
        var checkpoint = Plan.Checkpoint(report: report(hours: hours), hostSession: session)
        checkpoint.tick = 40
        checkpoint.worker = 100
        checkpoint.daemon = 50
        checkpoint.step = .pause
        return checkpoint
    }

    static func report(hours: Int = 168) -> Plan.Report {
        Plan.Report(
            run: "abc123", version: "0.9.0", commit: "c0ffee", clean: true, build: .release, app: "/OSMates.app",
            folder: "/tmp/week",
            host: ReleaseSoakPlan.Host(
                chip: "Apple M4 Pro", model: "Mac16,11", cores: 14, memory: 24 << 30, macOS: "27.1", name: "mac",
                user: "me"),
            machine: "it-week-abc123", base: "winbase-1", hours: hours, started: start)
    }

    static let asked = Plan.Request(commit: "c0ffee", clean: true, build: .release, app: "/OSMates.app", hours: 168)

    @Test func goesOnWithTheSameRequest() {
        let checkpoint = Self.checkpoint()
        #expect(
            Plan.resumption(of: checkpoint, asked: Self.asked, hostSession: "boot-1", clone: .kept)
                == .continue(hostRestarted: false))
        #expect(
            Plan.resumption(of: checkpoint, asked: Self.asked, hostSession: "boot-2", clone: .kept)
                == .continue(hostRestarted: true), "the week goes on after the Mac restarts")
        var other = Self.asked
        other.commit = "d00d"
        #expect(
            Plan.resumption(of: checkpoint, asked: other, hostSession: "boot-1", clone: .kept)
                == .abandon(.otherCommit("c0ffee")))
        other = Self.asked
        other.hours = 24
        guard
            case .abandon(.otherRequest(let text)) = Plan.resumption(
                of: checkpoint, asked: other, hostSession: "boot-1", clone: .kept)
        else {
            Issue.record("another length went on")
            return
        }
        #expect(text.contains("168 hours"), "\(text)")
        other = Self.asked
        other.build = .installed
        #expect(
            Plan.resumption(of: checkpoint, asked: other, hostSession: "boot-1", clone: .kept)
                != .continue(hostRestarted: false))
        #expect(
            Plan.resumption(of: checkpoint, asked: Self.asked, hostSession: "boot-1", clone: .gone)
                == .abandon(.cloneGone("it-week-abc123 is gone from the library")))
        var finished = checkpoint
        finished.finished = true
        #expect(Plan.resumption(of: finished, asked: other, hostSession: "boot-9", clone: .gone) == .finished)
    }

    @Test func resumesAfterTheMacRestarted() {
        var dirty = Self.asked
        dirty.clean = false
        let at = Self.start.addingTimeInterval(7200)
        let cut = Plan.resumed(Self.checkpoint(), asked: Self.asked, hostSession: "boot-1", panics: [], at: at)
        #expect(cut.report.resumes == [ReleaseSoakPlan.Resume(phase: "week", cycle: 40, cause: .processEnded, at: at)])
        #expect(cut.worker == 100)
        #expect(cut.step == .pause, "a cut in the same boot puts the pause back")
        let restarted = Plan.resumed(
            Self.checkpoint(), asked: dirty, hostSession: "boot-2", panics: ["Kernel-2026-11-21.panic"], at: at)
        #expect(restarted.report.resumes.map(\.cause) == [.hostRestarted])
        #expect(restarted.report.findings == [Plan.Finding(.host, "the Mac restarted with Kernel-2026-11-21.panic")])
        #expect(restarted.worker == nil)
        #expect(restarted.daemon == nil)
        #expect(restarted.step == nil)
        #expect(restarted.hostSession == "boot-2")
        #expect(!restarted.report.clean)
    }

    @Test func concludesTheReport() throws {
        var passed = Self.report()
        passed.samples = Self.week(rise: 0)
        passed.conclude(at: Self.start.addingTimeInterval(168 * 3600))
        #expect(passed.result == .passed)
        #expect(passed.partial == false)
        #expect(passed.segments.count == 1)
        let ended = passed.ended
        passed.conclude(at: .distantFuture)
        #expect(passed.ended == ended, "once")

        var leaked = Self.report()
        leaked.samples = Self.week(rise: 100 << 20)
        leaked.conclude(at: Self.start.addingTimeInterval(168 * 3600))
        #expect(leaked.result == .failed)
        #expect(leaked.allFindings.map(\.check) == [.growth])

        var short = Self.report(hours: 2)
        short.samples = Self.week(rise: 0, hours: 2)
        short.conclude(at: Self.start.addingTimeInterval(7200))
        #expect(short.result == .passed)
        #expect(short.partial == true, "under a week")

        var interrupted = Self.report()
        interrupted.interrupted = "the library's volume has 9 GB free"
        interrupted.conclude(at: Self.start)
        #expect(interrupted.result == .interrupted)
        interrupted.rounds = [Plan.Hour(index: 1, started: Self.start)]
        interrupted.rounds[0].findings = [Plan.Finding(.copy, "the copy came back changed")]
        #expect(interrupted.outcome == .failed, "a finding fails the run the host stopped later")

        var abandoned = Self.report()
        abandoned.wasAbandoned = true
        #expect(abandoned.outcome == .abandoned)
    }

    @Test func writesTheSeriesAndTheReport() throws {
        var report = Self.report(hours: 1)
        report.samples = Self.week(rise: 0, hours: 1)
        report.samples[0].thermal = "fair"
        report.conclude(at: Self.start.addingTimeInterval(3600))
        let lines = report.csv.split(separator: "\n")
        #expect(lines.count == 14)
        #expect(
            lines[0] == "tick,at,worker,footprint,peak,overBudget,daemon,disk,free,swapUsed,load,thermal,pressure,slept"
        )
        #expect(lines[1].hasPrefix("0,2027-01-15T08:00:00Z,100,"), "\(lines[1])")
        #expect(lines[1].split(separator: ",", omittingEmptySubsequences: false)[11] == "fair", "\(lines[1])")
        let decoded = try ReleaseSoakPlan.decoder.decode(Plan.Report.self, from: try report.encoded())
        #expect(decoded == report)
        let checkpoint = Plan.Checkpoint(report: report, hostSession: "boot-1")
        #expect(try ReleaseSoakPlan.decoder.decode(Plan.Checkpoint.self, from: try checkpoint.encoded()) == checkpoint)
    }

    // A testsuite per day and a testcase per hour, the hours not reached skipped; the judgements; the run.
    @Test func writesJUnit() throws {
        var report = Self.report(hours: 30)
        report.rounds = [Plan.Hour(index: 1, started: Self.start), Plan.Hour(index: 2, started: Self.start)]
        report.rounds[1].findings = [Plan.Finding(.share, "the share's copy came back changed")]
        report.rounds[1].notes = ["a sign-in at the login screen"]
        report.rounds[0].steps = ["copy": 2, "pause": 31]
        report.conclude(at: Self.start.addingTimeInterval(3 * 3600))
        let junit = report.junit
        #expect(junit.suites.map(\.name) == ["day 1", "day 2", "judgement", "run"])
        #expect(junit.suites[0].cases.count == 24)
        #expect(junit.suites[1].cases.map(\.name) == (25...30).map { "hour \($0)" })
        #expect(junit.suites[0].failures == 1)
        #expect(junit.suites[0].skipped == 22)
        #expect(junit.suites[0].cases[0].time == 33)
        #expect(junit.suites[0].cases[1].systemOut == "a sign-in at the login screen")
        #expect(junit.suites[2].cases.map(\.name) == ["budget", "growth", "restarts", "stalls"])
        if case .skipped(let message) = junit.suites[2].cases[1].result {
            #expect(message.contains("two windows"), "\(message)")
        } else {
            Issue.record("the growth was judged: \(junit.suites[2].cases[1].result)")
        }
        #expect(junit.suites[3].properties.contains(JUnitProperty("hours", "30")))
        #expect(junit.suites[3].properties.contains(JUnitProperty("result", "failed")))
        #expect(!(try junit.xml()).isEmpty)
    }
}
