import Foundation
import OSLog
import OSMatesApplication
import OSMatesDomain

// The trail's heads in the unified log: logged at notice level, and read back with log(1), whose ndjson names each
// entry's process, image path and user. OSLogStore.local() would need an entitlement Apple does not publish
// (ADR-0098 point 9).
public struct SystemLogAuditHeads: AuditHeads {
    public static let tool = URL(filePath: "/usr/bin/log")

    private let subsystem: String
    private let category: String
    private let imagePathSuffix: String
    private let userID: UInt32
    private let bound: Duration
    private let logger: Logger

    public init(
        imagePathSuffix: String, subsystem: String = "com.osmates.OSMates", category: String = "audit",
        userID: UInt32 = getuid(), bound: Duration = .seconds(120)
    ) {
        self.subsystem = subsystem
        self.category = category
        self.imagePathSuffix = imagePathSuffix
        self.userID = userID
        self.bound = bound
        logger = Logger(subsystem: subsystem, category: category)
    }

    public func publish(_ head: AuditHead) {
        logger.notice("\(head.message, privacy: .public)")
    }

    public func published(from start: Date, to end: Date) async throws -> [AuditHead] {
        let (status, output, errors) = try await Self.run(arguments(from: start, to: end), within: bound)
        guard status == 0 else {
            throw AuditHeadsError.unreadable(
                "log show exited \(status): \(String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }
        return try heads(in: output)
    }

    // log(1) takes whole seconds: the end is the second after it.
    func arguments(from start: Date, to end: Date) -> [String] {
        let format = Date.VerbatimFormatStyle(
            format:
                "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            timeZone: .current, calendar: Calendar(identifier: .gregorian))
        return [
            "show", "--style", "ndjson", "--start", start.formatted(format), "--end",
            end.addingTimeInterval(1).formatted(format), "--predicate",
            "subsystem == \"\(subsystem)\" AND category == \"\(category)\" AND processImagePath ENDSWITH \"\(imagePathSuffix)\"",
        ]
    }

    // log(1)'s keys are what it prints, not a published schema (ADR-0098 point 9): entries that all lack them mean they
    // changed, which verify says.
    func heads(in output: Data) throws -> [AuditHead] {
        let decoder = JSONDecoder()
        var entries = 0
        var decoded = 0
        var heads: [AuditHead] = []
        for line in AuditLine.lines(of: output).lines where (try? decoder.decode(Trailer.self, from: line)) == nil {
            entries += 1
            guard let entry = try? decoder.decode(LogEntry.self, from: line) else { continue }
            decoded += 1
            guard entry.userID == userID, entry.processImagePath.hasSuffix(imagePathSuffix),
                let date = LogEntry.date(entry.timestamp),
                let head = AuditHead(message: entry.eventMessage, source: .systemLog(date: date, pid: entry.processID))
            else { continue }
            heads.append(head)
        }
        guard entries == 0 || decoded > 0 else {
            throw AuditHeadsError.unreadable(
                "log show printed \(entries) entries without the keys osmatesd reads (timestamp, processImagePath, "
                    + "processID, userID, eventMessage); its output changed")
        }
        return heads
    }

    // What ends log(1)'s ndjson: {"count":0,"finished":1}.
    private struct Trailer: Decodable {
        var finished: Int
    }

    private struct LogEntry: Decodable {
        var timestamp: String
        var processImagePath: String
        var processID: Int32
        var userID: UInt32
        var eventMessage: String

        // 2026-10-28 14:03:12.123456+0700
        static func date(_ text: String) -> Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
            return formatter.date(from: text)
        }
    }

    // The output goes to a file, which never fills as a pipe would; a run past its bound is ended.
    private static func run(_ arguments: [String], within limit: Duration) async throws -> (Int32, Data, Data) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-audit-\(UUID().uuidString)")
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
        let status = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Int32, any Error>) in
            process.terminationHandler = { ended in continuation.resume(returning: ended.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
                return
            }
            let pid = process.processIdentifier
            Task {
                try? await Task.sleep(for: limit)
                if process.isRunning, process.processIdentifier == pid {
                    process.terminate()
                }
            }
        }
        return (status, try Data(contentsOf: outputFile), try Data(contentsOf: errorFile))
    }
}

public enum AuditHeadsError: Error, Equatable, Sendable, CustomStringConvertible {
    case unreadable(String)

    public var description: String {
        switch self {
        case .unreadable(let reason): reason
        }
    }
}
