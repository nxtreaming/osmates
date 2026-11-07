import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The outbox in memory; every write is counted.
public final class FakeReportOutbox: ReportOutbox {
    private struct State {
        var pending: [UUID: OutboxReport] = [:]
        var sent: [UUID: OutboxReport] = [:]
        var state: ReporterState?
        var writes = 0
        var readFailure: (any Error & Sendable)?
    }

    private let box = Mutex(State())

    public init() {}

    // What listing the waiting and the sent reports throws, as a folder that can't be read does.
    public var readFailure: (any Error & Sendable)? {
        get { box.withLock { $0.readFailure } }
        set { box.withLock { $0.readFailure = newValue } }
    }

    // Adds, removes, moves, clears and state saves.
    public var writes: Int {
        box.withLock { $0.writes }
    }

    public var savedState: ReporterState? {
        box.withLock { $0.state }
    }

    public func pending() throws -> [OutboxReport] {
        try box.withLock { state in
            if let failure = state.readFailure { throw failure }
            return Array(state.pending.values).sorted { $0.date < $1.date }
        }
    }

    public func contains(id: UUID) throws -> Bool {
        box.withLock { $0.pending[id] != nil }
    }

    public func add(_ report: OutboxReport) throws {
        box.withLock {
            $0.pending[report.id] = report
            $0.writes += 1
        }
    }

    // A file the app did not write, as another process could leave one.
    public func plant(_ report: OutboxReport) {
        box.withLock { $0.pending[report.id] = report }
    }

    public func remove(id: UUID) throws {
        box.withLock {
            $0.pending[id] = nil
            $0.writes += 1
        }
    }

    public func markSent(_ id: UUID, at date: Date) throws {
        box.withLock { state in
            state.writes += 1
            guard var report = state.pending.removeValue(forKey: id) else { return }
            report.date = date
            state.sent[id] = report
            let kept = state.sent.values.filter { date.timeIntervalSince($0.date) < ReportLimits.sentAge }
                .sorted { $0.date > $1.date }.prefix(ReportLimits.sent)
            state.sent = Dictionary(uniqueKeysWithValues: kept.map { ($0.id, $0) })
        }
    }

    public func sent() throws -> [OutboxReport] {
        try box.withLock { state in
            if let failure = state.readFailure { throw failure }
            return Array(state.sent.values).sorted { $0.date < $1.date }
        }
    }

    public func state() throws -> ReporterState {
        box.withLock { $0.state ?? ReporterState() }
    }

    public func setState(_ new: ReporterState) throws {
        box.withLock {
            $0.state = new
            $0.writes += 1
        }
    }

    public func clear(kind: ReportKind) throws {
        box.withLock { state in
            let removed = state.pending.values.filter { $0.kind == kind }
            guard !removed.isEmpty else { return }
            for report in removed { state.pending[report.id] = nil }
            state.writes += 1
        }
    }
}

// osmates.com as a script: the discovery's answer and each post's, in order; the last repeats. Every body is kept.
public final class FakeReportTransport: ReportTransport {
    private struct State {
        var discovery: ReportDiscovery
        var outcomes: [ReportSendOutcome]
        var discoveries = 0
        var bodies: [Data] = []
    }

    private let state: Mutex<State>

    public init(
        discovery: ReportDiscovery = .accepts(Set(ReportKind.allCases), maxBytes: ReportLimits.maximumBytes),
        outcomes: [ReportSendOutcome] = [.stored]
    ) {
        state = Mutex(State(discovery: discovery, outcomes: outcomes))
    }

    public var discovery: ReportDiscovery {
        get { state.withLock { $0.discovery } }
        set { state.withLock { $0.discovery = newValue } }
    }

    public var outcomes: [ReportSendOutcome] {
        get { state.withLock { $0.outcomes } }
        set { state.withLock { $0.outcomes = newValue } }
    }

    public var discoveries: Int {
        state.withLock { $0.discoveries }
    }

    public var bodies: [Data] {
        state.withLock { $0.bodies }
    }

    // Requests of any kind.
    public var requests: Int {
        state.withLock { $0.discoveries + $0.bodies.count }
    }

    public func endpoint() async -> ReportDiscovery {
        state.withLock {
            $0.discoveries += 1
            return $0.discovery
        }
    }

    public func send(_ data: Data) async -> ReportSendOutcome {
        state.withLock { state in
            state.bodies.append(data)
            let outcome = state.outcomes.first ?? .stored
            if state.outcomes.count > 1 {
                state.outcomes.removeFirst()
            }
            return outcome
        }
    }
}

// The switches in memory, as the defaults hold them; `isAllowed` false is a profile's AllowsReports, which keeps a
// switch from going on.
public final class FakeReportSwitches: ReportSwitches {
    private let state = Mutex<(on: [ReportSwitch: Date], allowed: Bool)>(([:], true))

    public init(on: [ReportSwitch: Date] = [:], allowed: Bool = true) {
        state.withLock {
            $0.on = on
            $0.allowed = allowed
        }
    }

    public var isAllowed: Bool {
        get { state.withLock { $0.allowed } }
        set { state.withLock { $0.allowed = newValue } }
    }

    public func since(_ which: ReportSwitch) -> Date? {
        state.withLock { $0.allowed ? $0.on[which] : nil }
    }

    public func set(_ which: ReportSwitch, on: Bool, at date: Date) {
        state.withLock { state in
            guard !on || state.allowed else { return }
            state.on[which] = on ? date : nil
        }
    }
}

// MetricKit's hangs as a test hands them over.
public final class FakeHangReports: HangReports {
    private let state = Mutex<(continuation: AsyncStream<HangReading>.Continuation?, starts: Int, stops: Int)>(
        (nil, 0, 0))

    public init() {}

    public var starts: Int {
        state.withLock { $0.starts }
    }

    public var stops: Int {
        state.withLock { $0.stops }
    }

    public var isReading: Bool {
        state.withLock { $0.continuation != nil }
    }

    public func start() -> AsyncStream<HangReading> {
        let (stream, continuation) = AsyncStream.makeStream(of: HangReading.self)
        state.withLock {
            $0.continuation?.finish()
            $0.continuation = continuation
            $0.starts += 1
        }
        return stream
    }

    public func stop() {
        state.withLock {
            $0.continuation?.finish()
            $0.continuation = nil
            $0.stops += 1
        }
    }

    public func deliver(_ reading: HangReading) {
        _ = state.withLock { $0.continuation }?.yield(reading)
    }
}
