import Darwin
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// The trail's heads in the unified log, as log(1)'s ndjson gives them back (ADR-0098 point 9).
@Suite struct SystemLogAuditHeadsTests {
    static let hash = String(repeating: "ab", count: 32)
    static let file = "000000000001-2026-10-28T07-03-12Z.jsonl"
    static let osmatesd = "/Contents/Helpers/osmatesd"

    static func entry(
        user: Int = 501, image: String = "/Applications/OSMates.app/Contents/Helpers/osmatesd",
        message: String = "audit head 12 \(hash) \(file)"
    ) -> String {
        #"{"timestamp":"2026-10-28 14:03:12.123456+0700","processImagePath":"\#(image)","processID":812,"#
            + #""processImageUUID":"9E1D","userID":\#(user),"subsystem":"com.osmates.OSMates","category":"audit","#
            + #""eventMessage":"\#(message)","messageType":"Default"}"#
    }

    @Test func parsesLogShowNdjson() throws {
        let output =
            [
                Self.entry(user: 502), Self.entry(image: "/tmp/osmatesd-copy"),
                Self.entry(message: "audit trail opened"),
                Self.entry(),
                #"{"count":4,"finished":1}"#,
            ].joined(separator: "\n") + "\n"
        let heads = try SystemLogAuditHeads(imagePathSuffix: Self.osmatesd, userID: 501).heads(in: Data(output.utf8))
        #expect(heads.count == 1)
        let head = try #require(heads.first)
        #expect(head.seq == 12 && head.hash == Self.hash && head.file == Self.file)
        guard case .systemLog(let date, let pid) = head.source else {
            Issue.record("\(head.source)")
            return
        }
        #expect(pid == 812)
        #expect(abs(date.timeIntervalSince1970 - 1_793_170_992.123) < 0.01)
    }

    // When log(1) prints entries none of whose keys are those read, its output changed: verify says so.
    @Test func callsEntriesWithoutItsKeysUnreadable() throws {
        let heads = SystemLogAuditHeads(imagePathSuffix: Self.osmatesd, userID: 501)
        let renamed = Self.entry().replacingOccurrences(of: "\"processID\"", with: "\"pid\"")
        #expect(throws: AuditHeadsError.self) {
            try heads.heads(in: Data((renamed + "\n" + #"{"count":1,"finished":1}"# + "\n").utf8))
        }
        #expect(try heads.heads(in: Data((#"{"count":0,"finished":1}"# + "\n").utf8)).isEmpty)
        #expect(try heads.heads(in: Data()).isEmpty)
    }

    @Test func asksLogShowForOSMatesAuditCategoryAndImageUpToTheEnd() throws {
        let start = Date(timeIntervalSince1970: 1_793_170_992.5)
        let arguments = SystemLogAuditHeads(imagePathSuffix: Self.osmatesd, category: "audit").arguments(
            from: start, to: start.addingTimeInterval(60))
        #expect(arguments.prefix(3) == ["show", "--style", "ndjson"])
        let at = { (option: String) in arguments.firstIndex(of: option).map { arguments[$0 + 1] } }
        let begins = try #require(at("--start"))
        let ends = try #require(at("--end"))
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        #expect(format.date(from: begins)?.timeIntervalSince1970 == 1_793_170_992)
        #expect(format.date(from: ends)?.timeIntervalSince1970 == 1_793_171_053, "the second after the end")
        #expect(
            arguments.last
                == #"subsystem == "com.osmates.OSMates" AND category == "audit" AND processImagePath ENDSWITH "/Contents/Helpers/osmatesd""#
        )
    }

    // A log that cannot be read says log's command, status and words, which verify reports (ADR-0244).
    @Test(.timeLimit(.minutes(1))) func aLogShowThatFailsSaysHowInItsWords() async throws {
        let tool = FileManager.default.temporaryDirectory.appending(path: "fake-log-\(UUID().uuidString).sh")
        try Data("#!/bin/sh\necho 'log: Must be admin to run show command' >&2\nexit 64\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        defer { try? FileManager.default.removeItem(at: tool) }
        let heads = SystemLogAuditHeads(imagePathSuffix: Self.osmatesd, tool: tool)
        await #expect {
            _ = try await heads.published(from: .now - 60, to: .now)
        } throws: { error in
            guard case AuditHeadsError.unreadable(let reason) = error else { return false }
            return reason.hasPrefix("\(tool.path) show --style ndjson ")
                && reason.hasSuffix(" exited with status 64: log: Must be admin to run show command")
        }
    }

    // An administrator reads the log; the runner logs a head of its own category and finds it with its own path.
    static var isAdministrator: Bool {
        var groups = [gid_t](repeating: 0, count: 64)
        let count = getgroups(Int32(groups.count), &groups)
        return count > 0 && groups.prefix(Int(count)).contains(80)
    }

    @Test(.enabled(if: isAdministrator), .timeLimit(.minutes(1))) func readsAHeadItPublished() async throws {
        let runner = "/" + ((Bundle.main.executablePath ?? CommandLine.arguments[0]) as NSString).lastPathComponent
        let heads = SystemLogAuditHeads(imagePathSuffix: runner, category: "audit-test")
        let seq = UInt64.random(in: 1...1_000_000_000)
        let head = AuditHead(seq: seq, hash: Self.hash, file: Self.file)
        let start = Date.now.addingTimeInterval(-5)
        heads.publish(head)
        var found: [AuditHead] = []
        for _ in 0..<20 where !found.contains(where: { $0.seq == seq }) {
            found = try await heads.published(from: start, to: .now)
            try await Task.sleep(for: .milliseconds(500))
        }
        let logged = try #require(found.first { $0.seq == seq }, "\(found)")
        #expect(logged.hash == Self.hash && logged.file == Self.file)
        guard case .systemLog(_, let pid) = logged.source else { return }
        #expect(pid == getpid())
    }
}
