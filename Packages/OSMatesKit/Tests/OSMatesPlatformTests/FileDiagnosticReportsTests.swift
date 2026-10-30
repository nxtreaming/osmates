import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

// macOS's report folders as the collector lists and reads them (ADR-0100 point 5).
@Suite(.timeLimit(.minutes(1))) final class FileDiagnosticReportsTests {
    static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "OSMatesDomainTests/Fixtures/Diagnostics")

    let root = FileManager.default.temporaryDirectory.appending(path: "reports-\(UUID().uuidString)")

    deinit {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: root.appending(path: "system").path)
        try? FileManager.default.removeItem(at: root)
    }

    // The fixtures in user/ and system/, changed now, as DiagnosticsUITests lays them out.
    func copyFixtures() throws {
        for folder in ["user", "system"] {
            let target = root.appending(path: folder)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            for name in try FileManager.default.contentsOfDirectory(atPath: Self.fixtures.appending(path: folder).path)
            {
                let copy = target.appending(path: name)
                try FileManager.default.copyItem(at: Self.fixtures.appending(path: "\(folder)/\(name)"), to: copy)
                try FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: copy.path)
            }
        }
    }

    @Test func listsReportsWithTheirRetiredOnes() throws {
        let user = root.appending(path: "user")
        try FileManager.default.createDirectory(at: user.appending(path: "Retired"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "system"), withIntermediateDirectories: true)
        for name in ["a.ips", "b.diag", "c.panic", "d.txt", "Retired/e.ips"] {
            try Data("x".utf8).write(to: user.appending(path: name))
        }
        try FileManager.default.createSymbolicLink(
            at: user.appending(path: "f.ips"), withDestinationURL: user.appending(path: "a.ips"))
        let old = user.appending(path: "old.ips")
        try Data("x".utf8).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date.now - 30 * 86400], ofItemAtPath: old.path)
        let listing = FileDiagnosticReports(testFolder: root).list(changedSince: .now - 86400)
        #expect(Set(listing.files.map(\.name)) == ["a.ips", "b.diag", "c.panic", "Retired/e.ips"])
        #expect(listing.unreadable.isEmpty)
    }

    @Test func namesAFolderItCannotRead() throws {
        let system = root.appending(path: "system")
        try FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "user"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: system.path)
        let listing = FileDiagnosticReports(testFolder: root).list(changedSince: .distantPast)
        #expect(listing.unreadable[.system] == "Permission denied", "\(listing.unreadable)")
    }

    @Test func refusesAFileOverItsLimit() throws {
        try copyFixtures()
        let reports = FileDiagnosticReports(testFolder: root)
        let panic = try #require(reports.list(changedSince: .distantPast).files.first { $0.name.hasPrefix("panic-") })
        #expect(throws: DiagnosticReportsError.self) { try reports.read(panic, limit: 1024) }
        #expect(try reports.read(panic, limit: 4 << 20).contains("panicString"))
    }

    @Test func readsTheHeadOfAFileOfAnySize() throws {
        let system = root.appending(path: "system")
        try FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "user"), withIntermediateDirectories: true)
        try Data(repeating: UInt8(ascii: "a"), count: 5 << 20).write(to: system.appending(path: "large.diag"))
        try Data("small\n".utf8).write(to: system.appending(path: "small.diag"))
        let reports = FileDiagnosticReports(testFolder: root)
        let files = reports.list(changedSince: .distantPast).files
        let large = try #require(files.first { $0.name == "large.diag" })
        let small = try #require(files.first { $0.name == "small.diag" })

        let head = try reports.head(large, limit: 1 << 20)
        #expect(head.text.utf8.count == 1 << 20 && head.goesOn)
        #expect(try reports.head(small, limit: 1 << 20) == DiagnosticReportHead(text: "small\n", goesOn: false))
        #expect(throws: DiagnosticReportsError.self) { try reports.read(large, limit: 4 << 20) }
    }

    // The deterministic proof of panic reports: the real adapter and the collector over the panic's fixture.
    @Test func putsThePanicAndTheMemoryReportIn() async throws {
        try copyFixtures()
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let collector = DiagnosticsCollector(
            service: supervisor, jobs: FakeJobList(), audit: FakeAuditService(), daemonLog: FakeDaemonLog(),
            log: FakeSystemLog(), reports: FileDiagnosticReports(testFolder: root), host: FakeHostFacts(),
            app: AppFacts(build: nil, path: "/Applications/OSMates.app", channel: nil, agents: []))
        let request = try DiagnosticsRequest(
            machine: nil, date: .now, timeZone: TimeZone(identifier: "Asia/Ho_Chi_Minh") ?? .gmt)
        let zip = try ZipReader(try await collector.collect(request) { _ in }.archive)
        let panic = try #require(zip.text("reports/panic-2026-10-26-231329.json"))
        #expect(panic.contains("\"panicString\" : \"panic(cpu 1 caller"))
        #expect(zip.text("reports/memory-2026-10-23-172010.json") != nil)
        #expect(zip.text("reports/crash-OSMatesWorker-2026-10-27-221501.ips") != nil)
        #expect(zip.entries.allSatisfy { !$0.name.contains("TextEdit") && !$0.name.contains("Example-Mac") })
    }
}
