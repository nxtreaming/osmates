import Foundation
import Testing

@testable import OSMatesDomain

// The unified log's entries as diagnostics write them, and the windows they are read in (ADR-0100 point 4).
@Suite struct SystemLogEntryTests {
    static let now = Date(timeIntervalSince1970: 1_793_170_992)

    @Test func writesOneLinePerEntry() {
        let entry = SystemLogEntry(
            date: Date(timeIntervalSince1970: 1_793_170_992.2), process: "osmatesd", processID: 512, userID: 501,
            subsystem: "com.osmates.OSMates", category: "storage", level: "notice",
            message: "first\nsecond \u{1B}[31mred\r")
        #expect(entry.line == "2026-10-28T07:03:12.200Z osmatesd[512] storage notice: first\n  second \\u{1b}[31mred")
        let bare = SystemLogEntry(
            date: Self.now, process: "kernel", processID: 0, userID: 0, subsystem: nil, category: nil, level: nil,
            message: "osmates")
        #expect(bare.line == "2026-10-28T07:03:12.000Z kernel[0] - -: osmates")
        #expect(bare.stream == .kernel && entry.stream == .osmates)
    }

    @Test func readsTheWindowNewestFirst() {
        let hour = 3600.0
        let windows = DiagnosticsLog.windows(ending: Self.now, length: .seconds(24 * 3600))
        #expect(
            windows == [
                DateInterval(start: Self.now - hour, end: Self.now),
                DateInterval(start: Self.now - 6 * hour, end: Self.now - hour),
                DateInterval(start: Self.now - 24 * hour, end: Self.now - 6 * hour),
            ])
        #expect(
            DiagnosticsLog.windows(ending: Self.now, length: .seconds(1800))
                == [DateInterval(start: Self.now - 1800, end: Self.now)])
        let boundary = Self.now - hour
        #expect(!DiagnosticsLog.keeps(boundary, in: windows[0], isOldest: false))
        #expect(DiagnosticsLog.keeps(boundary, in: windows[1], isOldest: false))
        #expect(DiagnosticsLog.keeps(Self.now - 24 * hour, in: windows[2], isOldest: true))
    }

    @Test func asksForOSMatesSparkleVirtualizationAndTheKernel() {
        let predicate = DiagnosticsLog.predicate(app: #"/Applications/My "OSMates".app"#)
        #expect(
            predicate
                == #"(subsystem == "com.osmates.OSMates" AND (processImagePath ENDSWITH "/Contents/MacOS/OSMates" OR processImagePath ENDSWITH "/Contents/Helpers/osmatesd" OR processImagePath ENDSWITH "/Contents/Helpers/osmates" OR processImagePath ENDSWITH "/Contents/Helpers/osmates-remoted" OR processImagePath ENDSWITH "/Contents/MacOS/OSMatesWorker")) OR (subsystem == "org.sparkle-project.Sparkle" AND (processImagePath ENDSWITH "/Contents/MacOS/OSMates" OR processImagePath BEGINSWITH "/Applications/My \"OSMates\".app/Contents/Frameworks/Sparkle.framework/" OR processImagePath CONTAINS "/com.osmates.OSMates/org.sparkle-project.Sparkle/")) OR (subsystem BEGINSWITH "com.apple.Virtualization" AND (logType == "error" OR logType == "fault")) OR (process == "kernel" AND composedMessage CONTAINS[c] "osmates")"#
        )
        #expect(DiagnosticsLog.keeps(userID: 0, of: 501, process: "kernel", imagePath: "/kernel", app: "/A.app"))
        #expect(
            DiagnosticsLog.keeps(
                userID: 0, of: 501, process: "Autoupdate",
                imagePath: "/A.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate", app: "/A.app"))
        #expect(
            !DiagnosticsLog.keeps(userID: 502, of: 501, process: "osmatesd", imagePath: "/x/osmatesd", app: "/A.app"))
        #expect(!DiagnosticsLog.keeps(userID: 0, of: 501, process: "osmatesd", imagePath: "/x/osmatesd", app: "/A.app"))
    }
}
