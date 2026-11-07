import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Settings > Privacy over a Reporter of fakes (ADR-0126 points 1, 12 and 14).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ReportsModelTests {
    nonisolated static let now = Date(timeIntervalSince1970: 1_793_500_000)

    let switches = FakeReportSwitches()
    let outbox = FakeReportOutbox()
    let transport = FakeReportTransport()
    let reports = FakeDiagnosticReports()

    func reporter() -> Reporter {
        Reporter(
            switches: switches, outbox: outbox, transport: transport, reports: reports, host: FakeHostFacts(),
            library: { LibraryListing() }, audit: FakeAuditService(), hangs: FakeHangReports(),
            app: ReportApp(version: "0.1.0", channel: .release),
            clock: ManualClock(), now: { Self.now })
    }

    func model(available: Bool = true) -> ReportsModel {
        ReportsModel(switches: switches, reporter: available ? reporter() : nil, now: { Self.now })
    }

    static func envelope(_ kind: ReportKind) throws -> OutboxReport {
        let app = ReportApp(version: "0.1.0", channel: .release)
        let mac = ReportMac(model: "Mac16,11", macOS: "27.0.1", macOSBuild: "26A434")
        let envelope: ReportEnvelope
        switch kind {
        case .usage:
            envelope = ReportEnvelope(
                app: app, mac: mac,
                usage: UsageDay(
                    day: "2026-11-02", memoryGiB: 24, systems: [], crashes: UsageDay.Crashes(), truncated: false))
        case .hang:
            envelope = ReportEnvelope(
                app: app, mac: mac,
                hang: HangSummary(
                    day: "2026-11-02", process: .app, version: "0.1.0", milliseconds: 4200, threads: [], binaries: []))
        case .crash:
            envelope = ReportEnvelope(
                app: app, mac: mac,
                crash: CrashSummary(
                    incident: UUID().uuidString, day: "2026-11-02", process: .daemon, version: "0.1.0", runTime: nil,
                    exception: CrashSummary.Exception(type: "EXC_CRASH", signal: "SIGABRT", code: 0, subtype: nil),
                    termination: nil, frames: [], backtrace: [], images: []))
        }
        return OutboxReport(id: envelope.id, kind: kind, date: now, data: try envelope.encoded())
    }

    @Test func unavailableWithoutURL() async {
        switches.set(.crashReports, on: true, at: Self.now)
        let model = model(available: false)
        #expect(!model.isAvailable && !model.canChange && !model.sendsCrashReports)
        await model.setUsageStatistics(true)
        #expect(!model.sendsUsageStatistics && switches.since(.usageStatistics) == nil)
    }

    @Test func togglingRecordsSinceAndRunsARound() async throws {
        let model = model()
        #expect(!model.sendsCrashReports && !model.sendsUsageStatistics)
        reports.add(
            "OSMatesWorker.ips", in: .user, modified: Self.now,
            text: try String(
                contentsOf: URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                    .appending(path: "OSMatesDomainTests/Fixtures/Reports/planted.ips"), encoding: .utf8))
        await model.setCrashReports(true)
        #expect(model.sendsCrashReports && switches.since(.crashReports) == Self.now)
        #expect(reports.reads == ["user/OSMatesWorker.ips"] && transport.requests == 0)
        await model.setUsageStatistics(true)
        #expect(model.sendsUsageStatistics && switches.since(.usageStatistics) == Self.now)
    }

    @Test func offClearsTheList() async throws {
        switches.set(.crashReports, on: true, at: Self.now)
        try outbox.add(try Self.envelope(.crash))
        try outbox.add(try Self.envelope(.hang))
        let model = model()
        await model.reload()
        #expect(model.waitingRows.count == 2)
        await model.setCrashReports(false)
        #expect(!model.sendsCrashReports && model.waitingRows.isEmpty)
    }

    @Test func managedLine() async {
        switches.set(.crashReports, on: true, at: Self.now)
        switches.isAllowed = false
        let model = model()
        #expect(model.isManagedOff && !model.canChange && !model.sendsCrashReports)
        await model.setCrashReports(true)
        #expect(!model.sendsCrashReports)
        switches.isAllowed = true
        #expect(switches.since(.crashReports) == nil)
    }

    @Test func waitingReasonsMatchOutcomes() async throws {
        switches.set(.usageStatistics, on: true, at: Self.now)
        try outbox.add(try Self.envelope(.usage))
        let reporter = reporter()
        let model = ReportsModel(switches: switches, reporter: reporter, now: { Self.now })
        transport.discovery = .missing
        await reporter.round()
        await model.reload()
        #expect(model.waiting == .notTaken)
        transport.discovery = .unreachable("offline")
        await reporter.round()
        await model.reload()
        #expect(model.waiting == .unreachable)
        transport.discovery = .accepts([.usage], maxBytes: 65536)
        await reporter.round()
        await model.reload()
        #expect(model.waiting == nil && model.lastSent == Self.now)
    }

    @Test func listsWaitingAndSent() async throws {
        switches.set(.crashReports, on: true, at: Self.now)
        switches.set(.usageStatistics, on: true, at: Self.now)
        let crash = try Self.envelope(.crash)
        let hang = try Self.envelope(.hang)
        let usage = try Self.envelope(.usage)
        for report in [crash, hang, usage] {
            try outbox.add(report)
        }
        try outbox.markSent(usage.id, at: Self.now)
        let model = model()
        await model.reload()
        #expect(Set(model.waitingRows.map(\.subject)) == [.crash(.daemon), .hang(.app, milliseconds: 4200)])
        #expect(model.sentRows.map(\.subject) == [.usage(try #require(ReportDay.interval("2026-11-02")).start)])
        #expect(model.waitingRows.first { $0.id == crash.id }?.json == String(decoding: crash.data, as: UTF8.self))
    }

    // A folder that can't be read says so, and its rows are unknown, not none (ADR-0126 point 12).
    @Test func aListingThatFailsSaysSoInsteadOfNone() async throws {
        try outbox.add(try Self.envelope(.crash))
        let model = model()
        await model.reload()
        #expect(model.waitingRows.count == 1 && model.listingFailure == nil)

        outbox.readFailure = CocoaError(.fileReadNoPermission)
        await model.reload()
        #expect(model.waitingRows.isEmpty && model.sentRows.isEmpty)
        #expect(model.listingFailure != nil)

        outbox.readFailure = nil
        await model.reload()
        #expect(model.waitingRows.count == 1 && model.listingFailure == nil)
    }
}
