import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The unified log as log(1) gives it: the entries inside each interval asked for, or a scripted failure.
public final class FakeSystemLog: SystemLogReader {
    public enum Script: Sendable {
        case answers
        case refuses(SystemLogProblem)
        // The first `calls` answer; then each read runs out of time.
        case timesOutAfter(calls: Int)
        // The first `calls` answer; then each read fails so.
        case failsAfter(calls: Int, SystemLogProblem)
        // Until cancelled, or out of time at its limit, as log(1) is ended at its bound.
        case hangs
    }

    private let state = Mutex<(entries: [SystemLogEntry], script: Script, asked: [DateInterval], predicates: [String])>(
        ([], .answers, [], []))

    public init(_ entries: [SystemLogEntry] = []) {
        state.withLock { $0.entries = entries }
    }

    public func add(_ entries: [SystemLogEntry]) {
        state.withLock { $0.entries += entries }
    }

    public var script: Script {
        get { state.withLock { $0.script } }
        set { state.withLock { $0.script = newValue } }
    }

    public var asked: [DateInterval] {
        state.withLock { $0.asked }
    }

    public var predicates: [String] {
        state.withLock { $0.predicates }
    }

    public func entries(in interval: DateInterval, predicate: String, within limit: Duration) async throws
        -> [SystemLogEntry]
    {
        let (script, calls, entries) = state.withLock { state in
            state.asked.append(interval)
            state.predicates.append(predicate)
            return (state.script, state.asked.count, state.entries)
        }
        switch script {
        case .answers: break
        case .refuses(let problem): throw problem
        case .timesOutAfter(let answering) where calls > answering: throw SystemLogProblem.timedOut
        case .timesOutAfter: break
        case .failsAfter(let answering, let problem) where calls > answering: throw problem
        case .failsAfter: break
        case .hangs:
            try await Task.sleep(for: limit)
            throw SystemLogProblem.timedOut
        }
        // log(1) takes whole seconds and the second after the end.
        return entries.filter { $0.date >= interval.start && $0.date <= interval.end.addingTimeInterval(1) }
    }
}

// Report folders in memory; every read is recorded.
public final class FakeDiagnosticReports: DiagnosticReports {
    private let state = Mutex<
        (
            files: [DiagnosticReportFile: String], unreadable: [DiagnosticReportFile.Folder: String], reads: [String],
            lists: Int
        )
    >(([:], [:], [], 0))

    public init() {}

    public func add(_ name: String, in folder: DiagnosticReportFile.Folder, modified: Date, text: String) {
        let file = DiagnosticReportFile(folder: folder, name: name, modified: modified, size: text.utf8.count)
        state.withLock { $0.files[file] = text }
    }

    public func refuse(_ folder: DiagnosticReportFile.Folder, because reason: String) {
        state.withLock { $0.unreadable[folder] = reason }
    }

    // Folder and name of each file read, in order.
    public var reads: [String] {
        state.withLock { $0.reads }
    }

    // How often the folders were listed.
    public var lists: Int {
        state.withLock { $0.lists }
    }

    public func list(changedSince date: Date) -> DiagnosticReportListing {
        state.withLock { state in
            state.lists += 1
            return DiagnosticReportListing(
                files: state.files.keys.filter { $0.modified >= date && state.unreadable[$0.folder] == nil }
                    .sorted { $0.name < $1.name },
                unreadable: state.unreadable)
        }
    }

    public func read(_ file: DiagnosticReportFile, limit: Int) throws -> String {
        try state.withLock { state in
            state.reads.append("\(file.folder.rawValue)/\(file.name)")
            guard let text = state.files[file] else { throw POSIXError(.ENOENT) }
            guard text.utf8.count <= limit else { throw POSIXError(.EFBIG) }
            return text
        }
    }

    public func head(_ file: DiagnosticReportFile, limit: Int) throws -> DiagnosticReportHead {
        try state.withLock { state in
            state.reads.append("\(file.folder.rawValue)/\(file.name)")
            guard let text = state.files[file] else { throw POSIXError(.ENOENT) }
            let bytes = text.utf8
            return DiagnosticReportHead(
                text: String(decoding: bytes.prefix(limit), as: UTF8.self), goesOn: bytes.count > limit)
        }
    }
}

public final class FakeHostFacts: HostFacts {
    private let state: Mutex<(facts: HostDescription, terms: HostTerms)>

    public static let mac = HostDescription(
        model: "Mac16,11", chip: "Apple M4 Pro", memory: 24 << 30, performanceCores: 8, efficiencyCores: 4,
        macOS: "27.0.1", macOSBuild: "26A434", locale: "en_VN", hypervisorSupport: true,
        virtualizationVersion: "308.1.7", isAdministrator: true)
    public static let person = HostTerms(
        home: "/Users/tester", userName: "tester", fullName: "Test Person", computerName: "Tester's Mac mini",
        localHostName: "Testers-Mac-mini")

    public init(facts: HostDescription = mac, terms: HostTerms = person) {
        state = Mutex((facts, terms))
    }

    public var isAdministrator: Bool {
        get { state.withLock { $0.facts.isAdministrator } }
        set { state.withLock { $0.facts.isAdministrator = newValue } }
    }

    public func facts() -> HostDescription {
        state.withLock { $0.facts }
    }

    public func personalTerms() -> HostTerms {
        state.withLock { $0.terms }
    }
}

public final class FakeDaemonLog: DaemonLog {
    private let state = Mutex<(text: String, asked: [(Date, Int)])>(("", []))

    public init(_ text: String = "") {
        state.withLock { $0.text = text }
    }

    public var asked: [Date] {
        state.withLock { $0.asked.map(\.0) }
    }

    public func daemonLog(since date: Date, limit: Int) async throws -> String {
        state.withLock { state in
            state.asked.append((date, limit))
            return String(decoding: state.text.utf8.suffix(limit), as: UTF8.self)
        }
    }
}

// The trail's records and machines as the app and the person read them, a page of `pageSize` at a time.
public final class FakeAuditService: AuditService {
    private let state = Mutex<(entries: [AuditEntry], machines: [AuditedMachine], queries: [AuditQuery])>(
        ([], [], []))
    private let pageSize: Int

    public init(entries: [AuditEntry] = [], machines: [AuditedMachine] = [], pageSize: Int = 2) {
        state.withLock {
            $0.entries = entries
            $0.machines = machines
        }
        self.pageSize = pageSize
    }

    public var queries: [AuditQuery] {
        state.withLock { $0.queries }
    }

    public func auditRecords(_ query: AuditQuery) async throws -> AuditPage {
        state.withLock { state in
            state.queries.append(query)
            let start =
                query.after.flatMap { cursor in
                    state.entries.firstIndex { $0.file == cursor.file && $0.line == cursor.line }.map { $0 + 1 }
                } ?? 0
            let page = Array(state.entries[min(start, state.entries.count)...].prefix(pageSize))
            let next =
                start + page.count < state.entries.count
                ? page.last.map { AuditCursor(file: $0.file, line: $0.line, offset: 0) } : nil
            return AuditPage(entries: page, next: next)
        }
    }

    public func auditMachines() async throws -> [AuditedMachine] {
        state.withLock { $0.machines }
    }

    public func verifyAudit() async throws -> AuditVerification {
        throw ServiceError.auditUnavailable("FakeAuditService keeps no chain")
    }
}

// osmatesd's jobs as a client lists them; nothing starts.
public final class FakeJobList: JobService {
    private let statuses: Mutex<[JobStatus]>

    public init(_ statuses: [JobStatus] = []) {
        self.statuses = Mutex(statuses)
    }

    public func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        throw ServiceError.invalidInput("FakeJobList starts no job")
    }

    public func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        guard let status = statuses.withLock({ $0.first { $0.id == id } }) else {
            throw ServiceError.noSuchJob(id.description)
        }
        return status
    }

    public func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        throw ServiceError.noSuchJob(id.description)
    }

    public func cancelJob(_ id: JobID) async throws {
        throw ServiceError.noSuchJob(id.description)
    }

    public func jobs() async throws -> [JobStatus] {
        statuses.withLock { $0 }
    }
}
