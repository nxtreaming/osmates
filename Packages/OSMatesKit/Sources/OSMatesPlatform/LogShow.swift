import Foundation
import Synchronization

// The one runner of `log show --style ndjson`, for the audit trail's heads and for diagnostics (ADR-0098 point 9,
// ADR-0100 point 4). OSLogStore.local() would need an entitlement Apple does not publish.
public enum LogShow {
    public static let tool = URL(filePath: "/usr/bin/log")
    // After SIGTERM at the bound, a run that goes on is killed.
    public static let killAfter = Duration.seconds(2)

    public struct Run: Sendable {
        public var status: Int32
        public var output: Data
        public var errors: String
        public var timedOut: Bool
    }

    // log(1) takes whole seconds in local time: the end is the second after it.
    public static func arguments(start: Date, end: Date, predicate: String) -> [String] {
        let format = Date.VerbatimFormatStyle(
            format:
                "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            timeZone: .current, calendar: Calendar(identifier: .gregorian))
        return [
            "show", "--style", "ndjson", "--start", start.formatted(format), "--end",
            end.addingTimeInterval(1).formatted(format), "--predicate", predicate,
        ]
    }

    // Output and errors go to files in the user's temporary folder, which never fill as a pipe would. A run past its
    // bound gets SIGTERM, and SIGKILL 2 seconds later; a cancel of the calling task ends it the same way.
    public static func run(_ arguments: [String], within limit: Duration, tool: URL = tool) async throws -> Run {
        try Task.checkCancellation()
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let outputFile = folder.appending(path: "output")
        let errorFile = folder.appending(path: "errors")
        FileManager.default.createFile(atPath: outputFile.path(percentEncoded: false), contents: nil)
        FileManager.default.createFile(atPath: errorFile.path(percentEncoded: false), contents: nil)
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = try FileHandle(forWritingTo: outputFile)
        process.standardError = try FileHandle(forWritingTo: errorFile)
        let timedOut = Mutex(false)
        let bound = Mutex<Task<Void, Never>?>(nil)
        let status = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, any Error>) in
                process.terminationHandler = { ended in continuation.resume(returning: ended.terminationStatus) }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let pid = process.processIdentifier
                // A cancel before the run found no process to end.
                if Task.isCancelled {
                    Task { await end(process, pid: pid) }
                }
                bound.withLock {
                    $0 = Task {
                        try? await Task.sleep(for: limit)
                        guard process.isRunning, process.processIdentifier == pid else { return }
                        timedOut.withLock { $0 = true }
                        await end(process, pid: pid)
                    }
                }
            }
        } onCancel: {
            let pid = process.processIdentifier
            Task { await end(process, pid: pid) }
        }
        bound.withLock { $0?.cancel() }
        try Task.checkCancellation()
        return Run(
            status: status, output: try Data(contentsOf: outputFile),
            errors: String(decoding: try Data(contentsOf: errorFile), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            timedOut: timedOut.withLock { $0 })
    }

    private static func end(_ process: Process, pid: Int32) async {
        guard pid > 0, process.isRunning else { return }
        process.terminate()
        try? await Task.sleep(for: killAfter)
        if process.isRunning, process.processIdentifier == pid {
            kill(pid, SIGKILL)
        }
    }

    // What ends log(1)'s ndjson: {"count":0,"finished":1}.
    private struct Trailer: Decodable {
        var finished: Int
    }

    // log(1)'s keys are what it prints, not a published schema (ADR-0098 point 9): the first five are required, and
    // diagnostics also read subsystem, category and messageType when they are there (ADR-0100 point 4).
    public struct Entry: Decodable, Sendable {
        public var timestamp: String
        public var processImagePath: String
        public var processID: Int32
        public var userID: UInt32
        public var eventMessage: String
        public var subsystem: String?
        public var category: String?
        public var messageType: String?

        // 2026-10-28 14:03:12.123456+0700
        public static func date(_ text: String) -> Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
            return formatter.date(from: text)
        }

        public var date: Date? { Self.date(timestamp) }
    }

    public struct KeysChanged: Error, CustomStringConvertible {
        public var entries: Int

        public var description: String {
            "log show printed \(entries) entries without the keys OSMates reads (timestamp, processImagePath, "
                + "processID, userID, eventMessage); its output changed"
        }
    }

    // Entries that all lack the required keys mean they changed.
    public static func entries(in output: Data) throws -> [Entry] {
        let decoder = JSONDecoder()
        var lines = 0
        var entries: [Entry] = []
        for line in output.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            guard (try? decoder.decode(Trailer.self, from: line)) == nil else { continue }
            lines += 1
            if let entry = try? decoder.decode(Entry.self, from: line) {
                entries.append(entry)
            }
        }
        guard lines == 0 || !entries.isEmpty else { throw KeysChanged(entries: lines) }
        return entries
    }
}
