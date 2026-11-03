import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesReports
import OSMatesTesting
import Testing

// The outbox's files in a temporary folder (ADR-0126 point 10).
@Suite(.timeLimit(.minutes(1))) struct FileReportOutboxTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-reports-\(UUID().uuidString)")
    let date = Date(timeIntervalSince1970: 1_793_500_000)

    var outbox: FileReportOutbox { FileReportOutbox(folder: folder.appending(path: "Reports")) }

    func report(_ kind: ReportKind, at date: Date) -> OutboxReport {
        OutboxReport(id: UUID(), kind: kind, date: date, data: Data("{\"kind\":\"\(kind.rawValue)\"}".utf8))
    }

    func mode(_ path: String) -> mode_t {
        var status = stat()
        return stat(path, &status) == 0 ? status.st_mode & 0o777 : 0
    }

    @Test func writesAtomicallyWithMode0600() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = self.report(.crash, at: date)
        try outbox.add(report)
        try outbox.setState(ReporterState(lastScan: date, lastUsageDay: "2026-11-02"))
        let pending = try outbox.pending()
        #expect(pending == [report])
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "Reports/outbox").path)
        #expect(files.count == 1 && files[0].hasPrefix("crash-") && !files.contains { $0.hasSuffix(".tmp") })
        #expect(mode(folder.appending(path: "Reports/outbox/\(files[0])").path) == 0o600)
        #expect(mode(folder.appending(path: "Reports/state.json").path) == 0o600)
        #expect(mode(folder.appending(path: "Reports").path) == 0o700)
        #expect(try outbox.state() == ReporterState(lastScan: date, lastUsageDay: "2026-11-02"))
    }

    @Test func createsNothingBeforeTheFirstWrite() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try outbox.pending().isEmpty && outbox.sent().isEmpty)
        #expect(try outbox.state() == ReporterState())
        try outbox.clear(kind: .crash)
        try outbox.remove(id: UUID())
        try outbox.markSent(UUID(), at: date)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func keepsSentFor30DaysAndAtMost50() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = report(.usage, at: date)
        try outbox.add(old)
        try outbox.markSent(old.id, at: date)
        for index in 0..<60 {
            let next = report(.hang, at: date)
            try outbox.add(next)
            try outbox.markSent(next.id, at: date.addingTimeInterval(86400 + Double(index)))
        }
        var sent = try outbox.sent()
        #expect(sent.count == 50 && !sent.contains { $0.id == old.id })
        #expect(sent.first?.date == date.addingTimeInterval(86400 + 10))
        let last = report(.crash, at: date)
        try outbox.add(last)
        try outbox.markSent(last.id, at: date.addingTimeInterval(32 * 86400))
        sent = try outbox.sent()
        #expect(try sent.map(\.id) == [last.id] && outbox.pending().isEmpty)
    }

    @Test func clearRemovesOneKind() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let crash = report(.crash, at: date)
        let hang = report(.hang, at: date.addingTimeInterval(1))
        let usage = report(.usage, at: date.addingTimeInterval(2))
        for report in [crash, hang, usage] {
            try outbox.add(report)
        }
        try outbox.clear(kind: .hang)
        #expect(try outbox.pending().map(\.id) == [crash.id, usage.id])
        try outbox.remove(id: crash.id)
        #expect(try outbox.pending().map(\.id) == [usage.id])
    }

    @Test func knowsWhatStillWaits() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = report(.hang, at: date)
        #expect(try !outbox.contains(id: report.id))
        try outbox.add(report)
        #expect(try outbox.contains(id: report.id))
        try outbox.clear(kind: .hang)
        #expect(try !outbox.contains(id: report.id))
    }

    @Test func takesNoSignInANamesTime() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = report(.crash, at: date)
        try outbox.add(report)
        let signed = ["+", "-"].map { sign in (sign, UUID()) }
        for (sign, id) in signed {
            let name = "crash-\(sign)\(Int64(date.timeIntervalSince1970 * 1000))-\(id.uuidString).json"
            try Data("{}".utf8).write(to: folder.appending(path: "Reports/outbox/\(name)"))
        }
        #expect(try outbox.contains(id: report.id))
        for (_, id) in signed {
            #expect(try !outbox.contains(id: id))
        }
    }

    // A FIFO's open waits for a writer; on its own thread, so a read that blocks fails the test instead of holding it.
    @Test func refusesAFIFOWithoutWaiting() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = report(.crash, at: date)
        try outbox.add(report)
        let reports = folder.appending(path: "Reports")
        #expect(mkfifo(reports.appending(path: "outbox/hang-1-\(UUID().uuidString).json").path, 0o600) == 0)
        #expect(mkfifo(reports.appending(path: "state.json").path, 0o600) == 0)
        let outbox = outbox
        let read = Locked<(pending: [OutboxReport], state: Bool)?>(nil)
        Thread {
            let pending = (try? outbox.pending()) ?? []
            let state = (try? outbox.state()) != nil
            read.withLock { $0 = (pending, state) }
        }.start()
        let done = try await Waiting.until(on: ContinuousClock(), timeout: .seconds(10), every: .milliseconds(10)) {
            read.value != nil
        }
        #expect(done && read.value?.pending == [report] && read.value?.state == false)
    }

    @Test func readsNoLinkAndCutsALargeFile() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let outboxFolder = folder.appending(path: "Reports/outbox")
        try FileManager.default.createDirectory(at: outboxFolder, withIntermediateDirectories: true)
        let large = outboxFolder.appending(path: "usage-1-\(UUID().uuidString).json")
        try Data(repeating: 0x20, count: ReportLimits.maximumBytes + 100).write(to: large)
        let link = outboxFolder.appending(path: "crash-2-\(UUID().uuidString).json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: large)
        #expect(try outbox.pending().map(\.data.count) == [ReportLimits.maximumBytes + 1])
    }
}
