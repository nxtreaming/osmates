import Foundation
import OSMatesProcess

// The one runner of `log show --style ndjson`, for the audit trail's heads and for diagnostics (ADR-0098 point 9,
// ADR-0100 point 4). OSLogStore.local() would need an entitlement Apple does not publish.
public enum LogShow {
    public static let tool = URL(filePath: "/usr/bin/log")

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

    public static func run(_ arguments: [String], within limit: Duration, tool: URL = tool) async throws -> Run {
        let ran = try await ChildProcess.run(tool, arguments, within: limit)
        return Run(
            status: ran.status, output: ran.output,
            errors: String(decoding: ran.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            timedOut: ran.timedOut)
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
