import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesReports
import Testing

// The Debug transport the UI and integration tests read (ADR-0126).
@Suite(.timeLimit(.minutes(1))) struct FolderReportTransportTests {
    @Test func writesEachBodyAndAnswersTheListedKinds() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-posted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let transport = FolderReportTransport(folder: folder, accepts: [.usage])
        #expect(await transport.endpoint() == .accepts([.usage], maxBytes: ReportLimits.maximumBytes))
        let usage = ReportEnvelope(
            app: ReportApp(version: "0.1.0", channel: .release),
            mac: ReportMac(model: "Mac16,11", macOS: "27.0.1", macOSBuild: "26A434"),
            usage: UsageDay(
                day: "2026-11-02", memoryGiB: 24, systems: [], crashes: UsageDay.Crashes(), truncated: false))
        let data = try usage.encoded()
        #expect(await transport.send(data) == .stored)
        #expect(await transport.send(data) == .duplicate)
        #expect(try Data(contentsOf: folder.appending(path: "\(usage.id.uuidString).json")) == data)
        #expect(await transport.send(Data("{}".utf8)) == .refused(400))
        #expect(await FolderReportTransport(folder: folder, accepts: nil).endpoint() == .missing)
    }
}
