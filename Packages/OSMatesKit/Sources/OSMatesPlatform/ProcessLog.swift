import Foundation
import OSLog
import OSMatesDomain

// What this process has logged, which it may read without privileges, in diagnostics' line format (ADR-0100 point 4).
public enum ProcessLog {
    struct Logged: Hashable {
        var thread: UInt64
        var entry: SystemLogEntry
    }

    public static func entries(subsystem: String = DiagnosticsLog.subsystem) throws -> String {
        try lines(since: nil, subsystem: subsystem)
    }

    // Since `date`, the newest `limit` bytes; osmatesd's daemonLog (ADR-0100 point 17).
    public static func text(since date: Date, limit: Int, subsystem: String = DiagnosticsLog.subsystem) throws
        -> String
    {
        DiagnosticsText.newest(try lines(since: date, subsystem: subsystem), limit: limit).text
    }

    private static func lines(since date: Date?, subsystem: String) throws -> String {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let predicate = NSPredicate(format: "subsystem == %@", subsystem)
        let position = date.map { store.position(date: $0) }
        let process = ProcessInfo.processInfo.processName
        let (pid, user) = (getpid(), getuid())
        let logged = try store.getEntries(at: position, matching: predicate).compactMap { $0 as? OSLogEntryLog }
            .filter { entry in date.map { entry.date >= $0 } ?? true }
            .map { entry in
                Logged(
                    thread: entry.threadIdentifier,
                    entry: SystemLogEntry(
                        date: entry.date, process: process, processID: pid, userID: user, subsystem: entry.subsystem,
                        category: entry.category, level: level(entry.level), message: entry.composedMessage
                    )
                )
            }
        return once(logged).map(\.line).joined(separator: "\n")
    }

    // OSLogStore can return a run of recent entries twice, each copy beside the first with its date and thread.
    static func once(_ logged: [Logged]) -> [SystemLogEntry] {
        var kept: [SystemLogEntry] = []
        var atDate: Set<Logged> = []
        for item in logged {
            if item.entry.date != kept.last?.date { atDate.removeAll(keepingCapacity: true) }
            if atDate.insert(item).inserted { kept.append(item.entry) }
        }
        return kept
    }

    static func level(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .debug: "debug"
        case .info: "info"
        case .notice: "notice"
        case .error: "error"
        case .fault: "fault"
        default: "-"
        }
    }
}
