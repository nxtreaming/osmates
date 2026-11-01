import Foundation
import Testing

@testable import OSMatesDomain

// Fixtures/Reports: the contract with osmates.com, whose tests read these files byte for byte (ADR-0126 point 9).
// OSMATES_WRITE_REPORT_FIXTURES=1 writes them from the encoders; otherwise each test holds its encoder to its file.
enum ReportFixtures {
    static let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/Reports")
    static let app = ReportApp(version: "0.1.0", channel: .release)
    static let mac = ReportMac(model: "Mac16,11", macOS: "27.0.1", macOSBuild: "26A434")
    static let writes = ProcessInfo.processInfo.environment["OSMATES_WRITE_REPORT_FIXTURES"] == "1"

    static func text(_ name: String) throws -> String {
        try String(contentsOf: folder.appending(path: name), encoding: .utf8)
    }

    static func hold(_ envelope: ReportEnvelope, to name: String) throws {
        let data = try envelope.encoded()
        let file = folder.appending(path: name)
        if writes {
            try data.write(to: file)
        }
        #expect(try Data(contentsOf: file) == data, "\(name) is not what the encoder writes")
        #expect(try ReportEnvelope.decode(data) == envelope)
    }

    // The worker's report of Fixtures/Diagnostics with its header and body changed.
    static func worker(_ change: (inout [String: Any], inout [String: Any]) -> Void = { _, _ in }) throws -> String {
        try changed(DiagnosticsFixtures.text("user/OSMatesWorker-2026-10-27-221501.ips"), change)
    }

    static func changed(_ ips: String, _ change: (inout [String: Any], inout [String: Any]) -> Void) throws -> String {
        let (header, body) = IPSReport.parse(ips)
        var first = try #require(header)
        var rest = try #require(body)
        change(&first, &rest)
        let encoded = { (object: [String: Any]) in
            String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        return try encoded(first) + "\n" + encoded(rest)
    }
}

@Suite struct ReportEnvelopeTests {
    static let usage = UsageDay(
        day: "2026-11-02", memoryGiB: 24,
        systems: [UsageDay.Machines(system: .linux, image: "debian-13", machines: 1, starts: 2, failedStarts: 0)],
        crashes: UsageDay.Crashes(), truncated: false)

    @Test func sortsKeys() throws {
        let envelope = ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, usage: Self.usage)
        let text = String(decoding: try envelope.encoded(), as: UTF8.self)
        let keys = ["\"app\":", "\"id\":", "\"kind\":", "\"mac\":", "\"schema\":", "\"usage\":"]
        let positions = try keys.map { try #require(text.range(of: $0)?.lowerBound, "\($0)") }
        #expect(positions == positions.sorted())
        #expect(!text.contains("\n") && !text.contains("\"crash\"") && !text.contains("\"hang\""))
    }

    @Test func givesEachReportItsOwnID() {
        let first = ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, usage: Self.usage)
        let second = ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, usage: Self.usage)
        #expect(first.id != second.id)
        #expect(first.schema == 1 && first.kind == .usage)
    }

    @Test func refusesMoreThan64KiB() throws {
        var usage = Self.usage
        usage.systems = Array(repeating: usage.systems[0], count: 2000)
        let envelope = ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, usage: usage)
        #expect(throws: ReportProblem.self) { try envelope.encoded() }
        let large = Data(repeating: UInt8(ascii: " "), count: ReportLimits.maximumBytes + 1)
        #expect(throws: ReportProblem.tooLarge(large.count)) { try ReportEnvelope.decode(large) }
    }

    @Test func checksThePatternsTheSiteChecks() throws {
        let good = ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, usage: Self.usage)
        try good.check()
        for build in ["25D771280a", "22F770820d", "26A5", "26A434"] {
            var security = good
            security.mac.macOSBuild = build
            try security.check()
        }
        var cases: [(String, ReportEnvelope)] = []
        var bad = good
        bad.app.version = "/Users/jane"
        cases.append(("version", bad))
        bad = good
        bad.mac.model = "Jane's Mac"
        cases.append(("model", bad))
        bad = good
        bad.mac.macOSBuild = "~/x"
        cases.append(("build", bad))
        bad = good
        bad.mac.macOSBuild = "26A4344444"
        cases.append(("build of seven digits", bad))
        bad = good
        bad.schema = 2
        cases.append(("schema", bad))
        bad = good
        bad.usage?.day = "2026-13-40"
        cases.append(("day", bad))
        bad = good
        bad.usage?.systems[0].image = "my-image"
        cases.append(("image", bad))
        bad = good
        bad.usage?.systems[0].starts = -1
        cases.append(("count", bad))
        bad = good
        bad.kind = .crash
        cases.append(("kind", bad))
        bad = good
        bad.hang = HangSummary(
            day: "2026-11-02", process: .app, version: "0.1.0", milliseconds: 1, threads: [], binaries: [])
        cases.append(("two payloads", bad))
        for (name, envelope) in cases {
            #expect(throws: ReportProblem.self, "\(name)") { try envelope.check() }
        }
        var crash = try CrashSummaryTests.planted()
        crash.images[0].name = "/Volumes/Secret/Acme"
        #expect(throws: ReportProblem.self) {
            try ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, crash: crash).check()
        }
        crash = try CrashSummaryTests.planted()
        crash.frames[0].image = crash.images.count
        #expect(throws: ReportProblem.self) {
            try ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, crash: crash).check()
        }
    }

    @Test func decodesOnlyWhatTheEncoderWrites() throws {
        let envelope = ReportEnvelope(app: ReportFixtures.app, mac: ReportFixtures.mac, usage: Self.usage)
        let data = try envelope.encoded()
        #expect(try ReportEnvelope.decode(data) == envelope)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["extra"] = "/Users/jane"
        let extended = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        #expect(throws: ReportProblem.notItsEncoding) { try ReportEnvelope.decode(extended) }
    }
}
