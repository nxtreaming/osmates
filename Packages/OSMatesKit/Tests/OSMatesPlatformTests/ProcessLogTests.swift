import Foundation
import OSLog
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// What this process logged, in diagnostics' line format: osmatesd's daemonLog and a worker's log (ADR-0100 point 17).
@Suite struct ProcessLogTests {
    @Test func readsThisProcessesOwnLinesNewestWithinItsLimit() throws {
        let category = "process-log-test"
        let start = Date.now.addingTimeInterval(-1)
        let marker = "process log \(UUID().uuidString)"
        let logger = Logger(subsystem: DiagnosticsLog.subsystem, category: category)
        logger.notice("first \(marker, privacy: .public)")
        logger.error("second \(marker, privacy: .public)")
        let text = try ProcessLog.text(since: start, limit: 1 << 20)
        let lines = text.split(separator: "\n").filter { $0.contains(marker) }
        #expect(lines.count == 2, "\(text.suffix(500))")
        #expect(lines.first?.contains("[\(getpid())] \(category) notice: first") == true)
        #expect(lines.last?.contains("\(category) error: second") == true)
        let tail = try ProcessLog.text(since: start, limit: 100)
        #expect(tail.utf8.count <= 100)
        #expect(try ProcessLog.text(since: .now.addingTimeInterval(60), limit: 1 << 20).isEmpty)
    }

    @Test func keepsOneOfAnEntryReturnedTwice() {
        let date = Date(timeIntervalSinceReferenceDate: 815_000_000.123_456)
        let later = date.addingTimeInterval(0.000_001)
        func logged(_ message: String, thread: UInt64 = 7, at date: Date = date) -> ProcessLog.Logged {
            ProcessLog.Logged(
                thread: thread,
                entry: SystemLogEntry(
                    date: date, process: "osmatesd", processID: 90, userID: 501, subsystem: DiagnosticsLog.subsystem,
                    category: "daemon", level: "notice", message: message
                )
            )
        }
        let kept = ProcessLog.once([
            logged("a"), logged("a"), logged("a", thread: 8), logged("b"), logged("a"), logged("a", at: later),
            logged("a", at: later),
        ])
        #expect(kept.map(\.message) == ["a", "a", "b", "a"])
        #expect(kept.map(\.date) == [date, date, date, later])
    }
}
