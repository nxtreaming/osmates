import Darwin
import Foundation
import OSLog
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import Testing

@testable import OSMatesPlatform

// The unified log through log(1): its ndjson, the account's refusal, its bound and a cancel (ADR-0100 point 4). The keys
// subsystem, category and messageType join ADR-0098's grey area; `readsAnEntryItLogged` is their canary.
@Suite(.timeLimit(.minutes(1))) struct SystemLogTests {
    static let capture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "OSMatesDomainTests/Fixtures/Diagnostics/log-show.ndjson")
    static let app = "/Applications/OSMates.app"

    @Test func parsesACaptureFromThisMac() throws {
        let entries = try LogShow.entries(in: Data(contentsOf: Self.capture))
        #expect(entries.count == 18)
        let log = SystemLog(app: Self.app, userID: 501)
        let converted = entries.compactMap(log.convert)
        #expect(converted.count == 18)
        let first = try #require(converted.first)
        #expect(first.process == "osmatesd" && first.category == "audit" && first.level == "notice")
        #expect(first.line.hasPrefix("2026-10-28T00:55:41.643Z osmatesd[88358] audit notice: audit head 1"))
    }

    @Test func showsADashForAMissingKey() throws {
        let line =
            #"{"timestamp":"2026-10-28 14:03:12.123456+0700","processImagePath":"/kernel","processID":0,"userID":0,"eventMessage":"osmates"}"#
        let entry = try #require(try LogShow.entries(in: Data(line.utf8)).first)
        let converted = try #require(SystemLog(app: Self.app, userID: 501).convert(entry))
        #expect(converted.line == "2026-10-28T07:03:12.123Z kernel[0] - -: osmates")
    }

    @Test func callsEntriesWithoutTheirKeysChanged() throws {
        let renamed = #"{"time":"x","path":"/kernel","pid":0}"# + "\n" + #"{"count":1,"finished":1}"#
        #expect(throws: LogShow.KeysChanged.self) { try LogShow.entries(in: Data(renamed.utf8)) }
        #expect(try LogShow.entries(in: Data(#"{"count":0,"finished":1}"#.utf8)).isEmpty)
    }

    @Test func keepsOnlyTheAccountsEntriesButTheKernelsAndSparkles() throws {
        let log = SystemLog(app: Self.app, userID: 501)
        func entry(user: Int, image: String) throws -> LogShow.Entry {
            let line =
                #"{"timestamp":"2026-10-28 14:03:12.123456+0700","processImagePath":"\#(image)","processID":1,"userID":\#(user),"eventMessage":"m"}"#
            return try #require(try LogShow.entries(in: Data(line.utf8)).first)
        }
        #expect(log.convert(try entry(user: 502, image: "/Applications/OSMates.app/Contents/Helpers/osmatesd")) == nil)
        #expect(log.convert(try entry(user: 0, image: "/kernel")) != nil)
        #expect(
            log.convert(
                try entry(user: 0, image: Self.app + "/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"))
                != nil)
        #expect(
            log.convert(
                try entry(
                    user: 0,
                    image: "/Users/x/Library/Caches/com.osmates.OSMates/org.sparkle-project.Sparkle/Installer/Updater"))
                != nil)
        #expect(log.convert(try entry(user: 0, image: "/usr/libexec/other")) == nil)
    }

    // A stand-in for log(1), a shell script.
    static func tool(_ script: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "fake-log-\(UUID().uuidString).sh")
        try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    static let window = DateInterval(start: .now - 60, end: .now)

    // The tool ignores SIGTERM and outlives the suite's limit: only the kill ends the run.
    @Test func killsAToolThatIgnoresItsBound() async throws {
        let watchdog = ToolWatchdog(bound: .seconds(40))
        let tool = try Self.tool("trap '' TERM\necho $$ > '\(watchdog.marker.path)'\nexec sleep 3600")
        defer {
            watchdog.end()
            try? FileManager.default.removeItem(at: tool)
        }
        await #expect(throws: SystemLogProblem.timedOut) {
            try await SystemLog(app: Self.app, tool: tool).entries(in: Self.window, predicate: "x", within: .seconds(1))
        }
        #expect(await !watchdog.overran(), "the run ended the tool, not the watchdog")
        // A shell killed before its echo leaves no pid.
        if let pid = watchdog.pid {
            #expect(kill(pid, 0) != 0, "the tool ended")
        }
    }

    @Test func callsTheAccountsRefusalNotAdministrator() async throws {
        let tool = try Self.tool("echo \"log: Must be admin to run 'show' command\" >&2\nexit 64")
        defer { try? FileManager.default.removeItem(at: tool) }
        await #expect(throws: SystemLogProblem.notAdministrator("log: Must be admin to run 'show' command")) {
            try await SystemLog(app: Self.app, tool: tool).entries(
                in: Self.window, predicate: "x", within: .seconds(10))
        }
    }

    // Any other failure keeps log's words, its command and its status (ADR-0244).
    @Test func anotherFailureSaysTheCommandItsStatusAndWords() async throws {
        let tool = try Self.tool("echo 'log: Could not open local log store' >&2\nexit 70")
        defer { try? FileManager.default.removeItem(at: tool) }
        await #expect {
            try await SystemLog(app: Self.app, tool: tool).entries(
                in: Self.window, predicate: "x", within: .seconds(10))
        } throws: { error in
            guard case SystemLogProblem.failed(let reason) = error else { return false }
            return reason.hasPrefix("\(tool.path) show --style ndjson --start ")
                && reason.hasSuffix(" exited with status 70: log: Could not open local log store")
        }
    }

    @Test func endsTheToolWhenItsTaskIsCancelled() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "fake-log-\(UUID().uuidString).pid")
        let tool = try Self.tool("echo $$ > '\(marker.path)'\nsleep 30")
        defer {
            try? FileManager.default.removeItem(at: tool)
            try? FileManager.default.removeItem(at: marker)
        }
        let task = Task {
            try await SystemLog(app: Self.app, tool: tool).entries(
                in: Self.window, predicate: "x", within: .seconds(60))
        }
        // Up to 30 seconds, so that a loaded host passes too.
        var pid: Int32?
        try await eventually(timeout: .seconds(30), every: .milliseconds(100)) {
            pid = ToolWatchdog.pid(in: marker)
            return pid != nil
        }
        let running = try #require(pid)
        task.cancel()
        _ = await task.result
        #expect(kill(running, 0) != 0, "the tool ended")
    }

    @Test func startsNoToolForACancelledTask() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "fake-log-\(UUID().uuidString).pid")
        let tool = try Self.tool("echo $$ > '\(marker.path)'\nsleep 30")
        defer {
            try? FileManager.default.removeItem(at: tool)
            try? FileManager.default.removeItem(at: marker)
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await LogShow.run(["show"], within: .seconds(60), tool: tool)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: marker.path), "the tool never started")
    }

    // An administrator reads the log, as SystemLogAuditHeadsTests.readsAHeadItPublished does.
    @Test(.enabled(if: SystemLogAuditHeadsTests.isAdministrator), .timeLimit(.minutes(1)))
    func readsAnEntryItLogged() async throws {
        let category = "diagnostics-test"
        let marker = "diagnostics canary \(UUID().uuidString)"
        let start = Date.now.addingTimeInterval(-5)
        Logger(subsystem: DiagnosticsLog.subsystem, category: category).notice("\(marker, privacy: .public)")
        let runner = "/" + ((Bundle.main.executablePath ?? CommandLine.arguments[0]) as NSString).lastPathComponent
        let predicate =
            "subsystem == \"\(DiagnosticsLog.subsystem)\" AND category == \"\(category)\" AND "
            + "processImagePath ENDSWITH \"\(runner)\""
        var found: SystemLogEntry?
        for _ in 0..<20 where found == nil {
            let entries = try await SystemLog(app: Self.app).entries(
                in: DateInterval(start: start, end: .now), predicate: predicate, within: .seconds(30))
            found = entries.first { $0.message == marker }
            if found == nil { try await Task.sleep(for: .milliseconds(500)) }
        }
        let entry = try #require(found)
        #expect(entry.subsystem == DiagnosticsLog.subsystem && entry.category == category && entry.level == "notice")
        #expect(entry.processID == getpid())
    }
}
