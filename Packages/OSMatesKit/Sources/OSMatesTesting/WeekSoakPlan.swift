import Foundation
import OSMatesDomain

// The week's soak's plan and judgement (ADR-0211).
public enum WeekSoakPlan {
    public typealias Finding = ReleaseSoakPlan.Finding
    public typealias Check = ReleaseSoakPlan.Check

    public static let defaultHours = 168
    public static let mostHours = 336

    public struct LengthError: Error, Hashable, CustomStringConvertible {
        public var text: String

        public init(text: String) {
            self.text = text
        }

        public var description: String {
            "OSMATES_SOAK_WEEK_HOURS is \(text), not a whole number of hours from 1 to \(WeekSoakPlan.mostHours)"
        }
    }

    // OSMATES_SOAK_WEEK_HOURS, which `make soak-week SOAK_HOURS=<n>` sets.
    public static func hours(_ text: String?) throws -> Int {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return defaultHours }
        guard let hours = Int(text), (1...mostHours).contains(hours) else { throw LengthError(text: text) }
        return hours
    }

    // A tick every 5 minutes reads the worker's memory; every third execs in the guest; every twelfth runs the round.
    public static let tickSeconds: TimeInterval = 300
    public static let execTicks = 3
    public static let roundTicks = 12
    public static let dayTicks = 288
    // osmatesd restarts on purpose once a day, at the day's twelfth hour.
    public static let daemonRestartTick = 144

    public enum Bounds {
        public static let exec: TimeInterval = 60
        public static let info: TimeInterval = 30
        // An agent silent this long ends the run: the guest is down.
        public static let silence: TimeInterval = 900
        public static let pause: TimeInterval = 30
        public static let resume: TimeInterval = 60
        public static let resize: TimeInterval = 10
        public static let clock = ReleaseSoakPlan.Bounds.clock
        public static let daemonRestart: TimeInterval = 60
        // Critical memory pressure this long stops the run as the host's.
        public static let pressure: TimeInterval = 600
    }

    public static let guestMemory = ReleaseSoakPlan.guestMemory
    public static let diskSize = ReleaseSoakPlan.diskSize
    public static let minimumMemory = ReleaseSoakPlan.minimumMemory
    // The floor, the clone's growth over a week and the run's folder, on the library's volume.
    public static let minimumFreeBytes: Int64 = 30_000_000_000
    public static let interruptBelowBytes = ReleaseSoakPlan.interruptBelowBytes
    public static let copyBytes = 16 << 20
    public static let fetchBytes = ReleaseSoakPlan.fetchBytes
    // ADR-0149's bound on a worker's growth over 20 restarts.
    public static let growthBound: Int64 = 64 << 20

    public struct DisplaySize: Codable, Hashable, Sendable, CustomStringConvertible {
        public var width: Int
        public var height: Int

        public init(_ width: Int, _ height: Int) {
            self.width = width
            self.height = height
        }

        public var description: String { "\(width)x\(height)" }
    }

    // Widths a multiple of 8, as the engine needs; each round takes the other.
    public static let displaySizes = [DisplaySize(1920, 1200), DisplaySize(1600, 1000)]

    public static func displaySize(round: Int) -> DisplaySize {
        displaySizes[round % displaySizes.count]
    }

    public enum Step: String, Codable, Hashable, Sendable, CaseIterable {
        case exec, copy, share, fetch, resize, pause, daemonRestart, end
    }

    public static let roundSteps: [Step] = [.copy, .share, .fetch, .resize, .pause]

    public static func lastTick(hours: Int) -> Int {
        hours * 3600 / Int(tickSeconds)
    }

    // An agent that did not answer is asked at every tick until it does or the silence ends the run.
    public static func steps(at tick: Int, hours: Int, silent: Bool = false) -> [Step] {
        var steps: [Step] = []
        if tick % execTicks == 0 || silent {
            steps.append(.exec)
        }
        if round(of: tick) != nil {
            steps += roundSteps
        }
        if tick % dayTicks == daemonRestartTick {
            steps.append(.daemonRestart)
        }
        if tick >= lastTick(hours: hours) {
            steps.append(.end)
        }
        return steps
    }

    public static func round(of tick: Int) -> Int? {
        tick > 0 && tick % roundTicks == 0 ? tick / roundTicks : nil
    }

    // The hour a tick's findings count in, from 1; tick 0 is the start's.
    public static func hour(of tick: Int) -> Int? {
        tick > 0 ? (tick + roundTicks - 1) / roundTicks : nil
    }

    public static func day(ofHour hour: Int) -> Int {
        (hour - 1) / 24 + 1
    }

    // The tick due now, never one done: after a cut the run skips what it missed rather than make it up.
    public static func nextTick(after last: Int?, elapsed: TimeInterval, hours: Int) -> Int {
        let due = max(0, Int((elapsed / tickSeconds).rounded(.down)))
        return min(lastTick(hours: hours), max(last.map { $0 + 1 } ?? 0, due))
    }

    // MARK: - Reads

    public struct Reading: Hashable, Sendable {
        public var worker: Int32?
        public var memory: MachineMemory?
        public var state: VirtualMachineState?
        public var pauseReason: PauseReason?
        public var daemon: Int32?
        // Seconds `vm info` took; nil when it did not answer.
        public var seconds: Double?
        // The clone's disk's private size on the Mac.
        public var disk: UInt64?

        public init(
            worker: Int32?, memory: MachineMemory?, state: VirtualMachineState?, pauseReason: PauseReason? = nil,
            daemon: Int32?, seconds: Double?, disk: UInt64? = nil
        ) {
            self.worker = worker
            self.memory = memory
            self.state = state
            self.pauseReason = pauseReason
            self.daemon = daemon
            self.seconds = seconds
            self.disk = disk
        }
    }

    public struct HostReading: Hashable, Sendable {
        public var free: Int64?
        public var swapUsed: UInt64?
        public var load: Double?
        public var thermal: String?
        public var pressure: MemoryPressureLevel?
        // Seconds the Mac slept since the last reading.
        public var slept: Double

        public init(
            free: Int64?, swapUsed: UInt64? = nil, load: Double? = nil, thermal: String? = nil,
            pressure: MemoryPressureLevel? = nil, slept: Double = 0
        ) {
            self.free = free
            self.swapUsed = swapUsed
            self.load = load
            self.thermal = thermal
            self.pressure = pressure
            self.slept = slept
        }
    }

    // One point of the memory series in report.json and memory.csv.
    public struct Sample: Codable, Hashable, Sendable {
        public var tick: Int
        public var at: Date
        public var worker: Int32?
        public var footprint: UInt64?
        public var peak: UInt64?
        public var isOverBudget: Bool?
        public var daemon: Int32?
        public var disk: UInt64?
        public var free: Int64?
        public var swapUsed: UInt64?
        public var load: Double?
        public var thermal: String?
        public var pressure: MemoryPressureLevel?
        public var slept: Double

        public init(tick: Int, at: Date, reading: Reading, host: HostReading) {
            self.tick = tick
            self.at = at
            worker = reading.worker
            footprint = reading.memory?.footprint
            peak = reading.memory?.peak
            isOverBudget = reading.memory?.isOverBudget
            daemon = reading.daemon
            disk = reading.disk
            free = host.free
            swapUsed = host.swapUsed
            load = host.load
            thermal = host.thermal
            pressure = host.pressure
            slept = host.slept
        }
    }

    public struct StepResult: Hashable, Sendable {
        public var step: Step
        public var seconds: Double?
        public var findings: [Finding]
        public var notes: [String]
        // exec: the agent answered.
        public var answered: Bool
        // daemonRestart: osmatesd's new process.
        public var daemon: Int32?
        // pause: from the pause to the agent's first answer after the resume, which the events then leave out.
        public var paused: DateInterval?

        public init(
            _ step: Step, seconds: Double? = nil, findings: [Finding] = [], notes: [String] = [], answered: Bool = true,
            daemon: Int32? = nil, paused: DateInterval? = nil
        ) {
            self.step = step
            self.seconds = seconds
            self.findings = findings
            self.notes = notes
            self.answered = answered
            self.daemon = daemon
            self.paused = paused
        }
    }

    // MARK: - Judging a tick

    public struct TickJudgement: Hashable, Sendable {
        public var findings: [Finding] = []
        public var notes: [String] = []
        public var workerChanged = false
        public var daemonChanged = false
        public var stalled = false

        public init() {}
    }

    // The worker and osmatesd the run last read or itself started; nil at the start and after a restart of the Mac.
    public static func judge(
        _ reading: Reading, expectedWorker: Int32?, expectedDaemon: Int32?, after samples: [Sample]
    ) -> TickJudgement {
        var judgement = TickJudgement()
        if let seconds = reading.seconds {
            if seconds > Bounds.info {
                judgement.findings.append(Finding(.stall, "vm info took \(Int(seconds)) s"))
                judgement.stalled = true
            }
        } else {
            judgement.findings.append(Finding(.stall, "vm info did not answer within \(Int(Bounds.info)) s"))
            judgement.stalled = true
        }
        if let worker = reading.worker {
            if let expectedWorker, expectedWorker != worker {
                judgement.findings.append(Finding(.worker, "worker \(expectedWorker) became \(worker)"))
                judgement.workerChanged = true
            }
        } else if reading.seconds != nil {
            judgement.findings.append(Finding(.worker, "no worker runs the machine"))
        }
        if let daemon = reading.daemon, let expectedDaemon, daemon != expectedDaemon {
            judgement.findings.append(Finding(.daemon, "osmatesd \(expectedDaemon) became \(daemon) on its own"))
            judgement.daemonChanged = true
        }
        if let finding = judgeMemory(reading.memory, worker: reading.worker, after: samples) {
            judgement.findings.append(finding)
        }
        return judgement
    }

    // Once a worker, as ADR-0149 point 7 judges the release soak's peak.
    public static func judgeMemory(_ memory: MachineMemory?, worker: Int32?, after samples: [Sample]) -> Finding? {
        guard let memory, memory.peak > memory.budget.bytes else { return nil }
        if let worker, let last = samples.last(where: { $0.peak != nil }), last.worker == worker,
            let peak = last.peak, peak > memory.budget.bytes
        {
            return nil
        }
        let (peak, budget) = (MachineMemory.spoken(memory.peak), MachineMemory.spoken(memory.budget.bytes))
        return Finding(
            .memory,
            "the worker's peak \(peak) passed its \(budget) budget; it takes \(MachineMemory.spoken(memory.footprint)) now"
        )
    }

    public struct EventJudgement: Hashable, Sendable {
        public var findings: [Finding] = []
        public var notes: [String] = []
        public var overBudget = 0
        public var guestRestarts = 0
        public var stalls = 0

        public init() {}
    }

    // An agent lost or silent within the run's own pause, and a minute after, is the pause's, not a stall.
    public static func judgeEvents(_ events: [VirtualMachineEvent], pauses: [DateInterval] = []) -> EventJudgement {
        var judgement = EventJudgement()
        for event in events {
            let text = String(describing: event.kind)
            switch event.kind {
            case .memoryOverBudget:
                judgement.findings.append(Finding(.memory, "osmatesd recorded memoryOverBudget: \(text)"))
                judgement.overBudget += 1
            case .memoryWithinBudget:
                judgement.notes.append("memoryWithinBudget: \(text)")
            case .restarted, .watchdogRestarting, .watchdogLeftStopped:
                judgement.findings.append(Finding(.restarted, text))
                judgement.guestRestarts += 1
            case .stopCodeShown, .guestKernelFault:
                judgement.findings.append(Finding(.bugcheck, text))
            case .agentLost, .guestUnresponsive:
                if !pauses.contains(where: { $0.contains(event.date) }) {
                    judgement.findings.append(Finding(.stall, text))
                    judgement.stalls += 1
                }
            case .state(.failed, _):
                judgement.findings.append(Finding(.worker, text))
            default:
                break
            }
        }
        return judgement
    }

    // MARK: - The series

    // A worker's part of the series, from its first sample to its last.
    public struct Segment: Codable, Hashable, Sendable {
        public var worker: Int32
        public var from: Date
        public var to: Date
        public var samples: Int

        public init(worker: Int32, from: Date, to: Date, samples: Int) {
            self.worker = worker
            self.from = from
            self.to = to
            self.samples = samples
        }

        public var seconds: TimeInterval { to.timeIntervalSince(from) }
    }

    public static func segments(of samples: [Sample]) -> [Segment] {
        var segments: [Segment] = []
        for sample in samples {
            guard let worker = sample.worker else { continue }
            if let index = segments.firstIndex(where: { $0.worker == worker }) {
                segments[index].to = sample.at
                segments[index].samples += 1
            } else {
                segments.append(Segment(worker: worker, from: sample.at, to: sample.at, samples: 1))
            }
        }
        return segments
    }

    // The first and the last seventh of the run: a day each in a week.
    public static func window(hours: Int) -> TimeInterval {
        Double(hours) * 3600 / 7
    }

    public struct Growth: Codable, Hashable, Sendable {
        public var worker: Int32
        public var window: TimeInterval
        // Medians of the worker's footprint over the first and the last window, and their samples.
        public var first: UInt64
        public var last: UInt64
        public var firstSamples: Int
        public var lastSamples: Int
        public var bytes: Int64
        public var bound: Int64

        public var isOverBound: Bool { bytes > bound }
    }

    // Over the longest-lived worker; nil when it did not live two windows or a window has fewer than 3 reads.
    public static func growth(of samples: [Sample], hours: Int) -> Growth? {
        let window = window(hours: hours)
        guard let longest = segments(of: samples).max(by: { $0.seconds < $1.seconds }), longest.seconds >= 2 * window
        else { return nil }
        let mine = samples.filter { $0.worker == longest.worker }
        let first = mine.filter { $0.at <= longest.from.addingTimeInterval(window) }.compactMap(\.footprint)
        let last = mine.filter { $0.at >= longest.to.addingTimeInterval(-window) }.compactMap(\.footprint)
        guard first.count >= 3, last.count >= 3, let start = median(first), let end = median(last) else { return nil }
        return Growth(
            worker: longest.worker, window: window, first: start, last: end, firstSamples: first.count,
            lastSamples: last.count, bytes: Int64(clamping: end) - Int64(clamping: start), bound: growthBound)
    }

    // The lower middle of an even count, so a value it reports was read.
    public static func median(_ values: [UInt64]) -> UInt64? {
        let sorted = values.sorted()
        return sorted.isEmpty ? nil : sorted[(sorted.count - 1) / 2]
    }

    public static func judgeGrowth(_ growth: Growth?) -> Finding? {
        guard let growth, growth.isOverBound else { return nil }
        return Finding(
            .growth,
            "worker \(growth.worker) grew \(MachineMemory.spoken(UInt64(growth.bytes))) from the first "
                + "\(hoursText(growth.window)) to the last, over the \(MachineMemory.spoken(UInt64(growth.bound))) bound: "
                + "\(MachineMemory.spoken(growth.first)) to \(MachineMemory.spoken(growth.last))")
    }

    static func hoursText(_ seconds: TimeInterval) -> String {
        let hours = seconds / 3600
        return hours == hours.rounded() ? "\(Int(hours)) hours" : String(format: "%.1f hours", hours)
    }

    // A week's claim needs the asked length, a week or more, on one worker; one interval of slack.
    public static func coversTheLength(_ samples: [Sample], hours: Int) -> Bool {
        let longest = segments(of: samples).map(\.seconds).max() ?? 0
        return longest >= Double(hours) * 3600 - tickSeconds
    }

    // MARK: - The report

    public struct Hour: Codable, Hashable, Sendable {
        public var index: Int
        public var started: Date
        // Seconds each step of the round took.
        public var steps: [String: Double]
        public var findings: [Finding]
        public var notes: [String]

        public init(index: Int, started: Date) {
            self.index = index
            self.started = started
            steps = [:]
            findings = []
            notes = []
        }
    }

    public struct Counts: Codable, Hashable, Sendable {
        public var overBudget = 0
        public var guestRestarts = 0
        public var workerRestarts = 0
        public var stalls = 0
        public var skippedTicks = 0

        public init() {}
    }

    public struct Report: Codable, Hashable, Sendable {
        public enum Result: String, Codable, Hashable, Sendable {
            case passed, failed
            // The host's room or memory stopped the run, which is no failure of OSMates.
            case interrupted
            // Another commit's or request's run, or its clone went.
            case abandoned
        }

        public var run: String
        public var version: String
        public var commit: String
        public var clean: Bool
        public var build: ReleaseSoakPlan.Build
        public var app: String
        public var folder: String
        public var host: ReleaseSoakPlan.Host
        public var machine: String
        public var base: String
        public var guestMemory: UInt64
        public var memoryBudget: UInt64?
        public var hours: Int
        // The week's start, after the clone's set-up and the guest's memory fill.
        public var started: Date
        public var ended: Date?
        public var samples: [Sample]
        public var rounds: [Hour]
        public var counts: Counts
        public var daemonRestarts: ReleaseSoakPlan.DaemonRestarts
        public var resumes: [ReleaseSoakPlan.Resume]
        public var abandoned: [ReleaseSoakPlan.Abandoned]
        // The run's own: the start, the end, what ended it.
        public var findings: [Finding]
        public var interrupted: String?
        public var wasAbandoned: Bool
        public var segments: [Segment]
        public var growth: Growth?
        public var partial: Bool?
        public var result: Result?

        public init(
            run: String, version: String, commit: String, clean: Bool, build: ReleaseSoakPlan.Build, app: String,
            folder: String, host: ReleaseSoakPlan.Host, machine: String, base: String, hours: Int, started: Date
        ) {
            self.run = run
            self.version = version
            self.commit = commit
            self.clean = clean
            self.build = build
            self.app = app
            self.folder = folder
            self.host = host
            self.machine = machine
            self.base = base
            guestMemory = WeekSoakPlan.guestMemory
            self.hours = hours
            self.started = started
            samples = []
            rounds = []
            counts = Counts()
            daemonRestarts = ReleaseSoakPlan.DaemonRestarts()
            resumes = []
            abandoned = []
            findings = []
            wasAbandoned = false
            segments = []
        }

        public var allFindings: [Finding] {
            rounds.flatMap(\.findings) + findings
        }

        // A finding fails the run even when the host stopped it later.
        public var outcome: Result {
            if wasAbandoned { return .abandoned }
            if !allFindings.isEmpty { return .failed }
            if interrupted != nil { return .interrupted }
            return ended != nil ? .passed : .failed
        }

        public mutating func conclude(at date: Date) {
            guard ended == nil else { return }
            ended = date
            segments = WeekSoakPlan.segments(of: samples)
            growth = WeekSoakPlan.growth(of: samples, hours: hours)
            if let finding = WeekSoakPlan.judgeGrowth(growth) {
                findings.append(finding)
            }
            partial = hours < WeekSoakPlan.defaultHours || !WeekSoakPlan.coversTheLength(samples, hours: hours)
            result = outcome
        }

        public mutating func hour(_ index: Int, at date: Date) -> Int {
            if let found = rounds.firstIndex(where: { $0.index == index }) { return found }
            rounds.append(Hour(index: index, started: date))
            return rounds.count - 1
        }

        public func encoded() throws -> Data {
            try ReleaseSoakPlan.encoder.encode(self)
        }

        // The series for a chart: one line a sample.
        public var csv: String {
            func text<T>(_ value: T?) -> String { value.map { "\($0)" } ?? "" }
            let rows = samples.map { sample in
                [
                    "\(sample.tick)", sample.at.formatted(.iso8601), text(sample.worker), text(sample.footprint),
                    text(sample.peak), text(sample.isOverBudget), text(sample.daemon), text(sample.disk),
                    text(sample.free), text(sample.swapUsed), text(sample.load), text(sample.thermal),
                    text(sample.pressure?.rawValue), String(format: "%.0f", sample.slept),
                ].joined(separator: ",")
            }
            return
                (["tick,at,worker,footprint,peak,overBudget,daemon,disk,free,swapUsed,load,thermal,pressure,slept"]
                + rows)
                .joined(separator: "\n") + "\n"
        }
    }

    // MARK: - Checkpoints and resuming

    // Written after every tick and before every step, in .build/soak-week/<run>/checkpoint.json.
    public struct Checkpoint: Codable, Hashable, Sendable {
        public var report: Report
        // kern.bootsessionuuid of the Mac's boot the run last ran in.
        public var hostSession: String
        public var tick: Int?
        public var eventMark: UInt64
        public var worker: Int32?
        public var daemon: Int32?
        // The step a cut may have left half done, such as a pause.
        public var step: Step?
        public var silentSince: Date?
        public var criticalSince: Date?
        public var pauses: [DateInterval]
        public var finished: Bool
        public var written: Date

        public init(report: Report, hostSession: String, eventMark: UInt64 = 0) {
            self.report = report
            self.hostSession = hostSession
            self.eventMark = eventMark
            pauses = []
            finished = false
            written = report.started
        }

        public func encoded() throws -> Data {
            try ReleaseSoakPlan.encoder.encode(self)
        }
    }

    // What a `make soak-week` asks for, which a cut run must have asked for too to go on.
    public struct Request: Hashable, Sendable {
        public var commit: String
        public var clean: Bool
        public var build: ReleaseSoakPlan.Build
        public var app: String
        public var hours: Int

        public init(commit: String, clean: Bool, build: ReleaseSoakPlan.Build, app: String, hours: Int) {
            self.commit = commit
            self.clean = clean
            self.build = build
            self.app = app
            self.hours = hours
        }
    }

    public enum Resumption: Hashable, Sendable {
        // After a restart of the Mac the clone is started again, on a new worker.
        case `continue`(hostRestarted: Bool)
        case abandon(ReleaseSoakPlan.Abandon)
        case finished
    }

    // The same request goes on with its clone, also after the Mac restarted; anything else starts again.
    public static func resumption(
        of checkpoint: Checkpoint, asked: Request, hostSession: String, clone: ReleaseSoakPlan.Clone
    ) -> Resumption {
        if checkpoint.finished { return .finished }
        let report = checkpoint.report
        guard report.commit == asked.commit else { return .abandon(.otherCommit(report.commit)) }
        if report.build != asked.build || report.app != asked.app {
            return .abandon(
                .otherRequest(
                    "the run soaked the \(report.build.rawValue) build at \(report.app), and this make soak-week asks "
                        + "for the \(asked.build.rawValue) build at \(asked.app)"))
        }
        if report.hours != asked.hours {
            return .abandon(
                .otherRequest("the run soaks \(report.hours) hours, and this make soak-week asks for \(asked.hours)"))
        }
        switch clone {
        case .kept: break
        case .gone: return .abandon(.cloneGone("\(report.machine) is gone from the library"))
        case .baseGone(let base): return .abandon(.cloneGone("\(report.machine)'s base \(base) is gone"))
        }
        return .continue(hostRestarted: checkpoint.hostSession != hostSession)
    }

    // A panic report since the last checkpoint is a finding; a tree with changes in its code at any start stays so.
    public static func resumed(
        _ checkpoint: Checkpoint, asked: Request, hostSession: String, panics: [String], at date: Date
    ) -> Checkpoint {
        var checkpoint = checkpoint
        let restarted = checkpoint.hostSession != hostSession
        checkpoint.report.clean = checkpoint.report.clean && asked.clean
        checkpoint.report.resumes.append(
            ReleaseSoakPlan.Resume(
                phase: "week", cycle: checkpoint.tick ?? 0, cause: restarted ? .hostRestarted : .processEnded, at: date)
        )
        if restarted {
            checkpoint.report.findings += panics.map { Finding(.host, "the Mac restarted with \($0)") }
            // The machine lost power with the Mac: its worker and osmatesd are new.
            checkpoint.worker = nil
            checkpoint.daemon = nil
            checkpoint.silentSince = nil
            checkpoint.criticalSince = nil
            checkpoint.step = nil
            checkpoint.pauses = []
        }
        checkpoint.hostSession = hostSession
        return checkpoint
    }
}
