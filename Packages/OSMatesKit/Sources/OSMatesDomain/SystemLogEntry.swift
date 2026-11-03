import Foundation

// One entry of the unified log, as diagnostics write it (ADR-0100 point 4).
public struct SystemLogEntry: Hashable, Sendable {
    public enum Stream: String, CaseIterable, Sendable {
        case osmates
        case virtualization
        case kernel
        case sparkle

        public var path: String { "logs/\(rawValue).log" }
    }

    public var date: Date
    public var process: String
    public var processID: Int32
    public var userID: UInt32
    public var subsystem: String?
    public var category: String?
    public var level: String?
    public var message: String

    public init(
        date: Date, process: String, processID: Int32, userID: UInt32, subsystem: String?, category: String?,
        level: String?, message: String
    ) {
        self.date = date
        self.process = process
        self.processID = processID
        self.userID = userID
        self.subsystem = subsystem
        self.category = category
        self.level = level
        self.message = message
    }

    public var stream: Stream {
        switch subsystem {
        case DiagnosticsLog.subsystem: .osmates
        case DiagnosticsLog.sparkle: .sparkle
        case let subsystem? where subsystem.hasPrefix(DiagnosticsLog.virtualization): .virtualization
        default: process == "kernel" ? .kernel : .osmates
        }
    }

    // 2026-10-28T07:06:08.200Z osmatesd[512] storage notice: <message>, its further lines indented by two spaces, every
    // line escaped as guest text is.
    public var line: String {
        let head =
            "\(DiagnosticsJSON.timestamp(date)) \(process)[\(processID)] \(category ?? "-") \(level ?? "-"): "
        return DiagnosticsText.split(message).enumerated().map { index, line in
            (index == 0 ? head : "  ") + GuestText.escaped(String(line))
        }.joined(separator: "\n")
    }
}

public enum DiagnosticsLog {
    public static let subsystem = "com.osmates.OSMates"
    public static let sparkle = "org.sparkle-project.Sparkle"
    public static let virtualization = "com.apple.Virtualization"
    public static let imagePaths = [
        "/Contents/MacOS/OSMates", "/Contents/Helpers/osmatesd", "/Contents/Helpers/osmates",
        "/Contents/Helpers/osmates-remoted", "/Contents/MacOS/OSMatesWorker",
    ]
    // Where Sparkle runs its installer from, outside the app.
    public static let sparkleCaches = "/com.osmates.OSMates/org.sparkle-project.Sparkle/"

    // OSMates' own processes, Sparkle from the app, Virtualization's errors and faults, and the kernel's lines that
    // name OSMates. `app` is the app's path.
    public static func predicate(app: String) -> String {
        let quoted = { (text: String) in
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                + "\""
        }
        let own = imagePaths.map { "processImagePath ENDSWITH \(quoted($0))" }.joined(separator: " OR ")
        let sparklePaths = [
            "processImagePath ENDSWITH \(quoted("/Contents/MacOS/OSMates"))",
            "processImagePath BEGINSWITH \(quoted(app + "/Contents/Frameworks/Sparkle.framework/"))",
            "processImagePath CONTAINS \(quoted(sparkleCaches))",
        ].joined(separator: " OR ")
        return "(subsystem == \(quoted(subsystem)) AND (\(own))) OR (subsystem == \(quoted(sparkle)) AND "
            + "(\(sparklePaths))) OR (subsystem BEGINSWITH \(quoted(virtualization)) AND (logType == \"error\" OR "
            + "logType == \"fault\")) OR (process == \"kernel\" AND composedMessage CONTAINS[c] \"osmates\")"
    }

    // An entry of another user counts only from the kernel, and from Sparkle, whose installer may run as root.
    public static func keeps(userID: UInt32, of account: UInt32, process: String, imagePath: String, app: String)
        -> Bool
    {
        guard userID != account else { return true }
        guard userID == 0 else { return false }
        return process == "kernel" || imagePath.hasPrefix(app + "/Contents/Frameworks/Sparkle.framework/")
            || imagePath.contains(sparkleCaches)
    }

    // The request's window in pieces read newest first: the last hour, then up to 6 hours, 24 hours and 7 days.
    public static func windows(ending end: Date, length: Duration) -> [DateInterval] {
        let start = end.addingTimeInterval(-length.timeInterval)
        var windows: [DateInterval] = []
        var upper = end
        for hours in [1, 6, 24, 7 * 24] {
            let lower = max(start, end.addingTimeInterval(-Double(hours) * 3600))
            guard lower < upper else { break }
            windows.append(DateInterval(start: lower, end: upper))
            upper = lower
        }
        return windows
    }

    // Each instant belongs to one window: a window keeps what is after its start and up to its end, and the oldest its
    // start too.
    public static func keeps(_ date: Date, in window: DateInterval, isOldest: Bool) -> Bool {
        date <= window.end && (date > window.start || (isOldest && date == window.start))
    }
}
