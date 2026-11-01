import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesReports
import OSMatesTesting
import Testing

// The app's round of reports in the test process, on a library Debian 13 machine whose worker crashes (ADR-0126). It
// reads the person's real crash reports and osmatesd's trail through the command line, writes into a temporary outbox
// and a folder in place of osmates.com, and never touches the person's defaults or Reports folder.
extension IntegrationTests {
    @Suite(.serialized) struct Reports {
        let environment = IntegrationEnvironment.current

        // osmatesd's trail as `osmates audit` prints it, which a process outside OSMates' programs can read.
        struct CommandLineAudit: AuditService {
            let environment: IntegrationEnvironment

            func auditRecords(_ query: AuditQuery) async throws -> AuditPage {
                var arguments = ["audit", "show", "--json"]
                if let since = query.since {
                    arguments += ["--since", since.formatted(.iso8601)]
                }
                let lines = try IntegrationEnvironment.run(environment.cli, arguments).split(separator: "\n")
                return AuditPage(
                    entries: lines.enumerated().map { AuditEntry(file: "cli", line: $0 + 1, text: String($1)) },
                    next: nil)
            }

            func auditMachines() async throws -> [AuditedMachine] {
                try JSONDecoder().decode(
                    [AuditedMachine].self,
                    from: Data(IntegrationEnvironment.run(environment.cli, ["audit", "machines", "--json"]).utf8))
            }

            func verifyAudit() async throws -> AuditVerification {
                throw ServiceError.auditUnavailable("not read here")
            }
        }

        @Test(.timeLimit(.minutes(20))) func sendsAWorkersCrashAndTheDaysUsage() async throws {
            let environment = try #require(environment)
            let info = try #require(NSDictionary(contentsOf: environment.app.appending(path: "Contents/Info.plist")))
            let version = try #require(info["CFBundleShortVersionString"] as? String)
            let folder = environment.workDirectory.appending(path: "reports-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let since = Date()
            let name = "reports-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            let hostName = try environment.run(environment.cli, "vm", "exec", name, "--", "hostname")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let worker = try #require(
                try environment.virtualMachines().first { $0.name == name }?.workerProcessIdentifier)
            #expect(kill(worker, SIGSEGV) == 0)

            let reports = FileDiagnosticReports.standard
            var crashes: [DiagnosticReportFile] = []
            #expect(
                try await environment.eventually(timeout: .seconds(120), every: .seconds(2)) {
                    crashes = reports.list(changedSince: since).files.filter {
                        $0.folder == .user && $0.name.hasPrefix("OSMatesWorker")
                    }
                    return !crashes.isEmpty
                }, "macOS wrote no crash report of the worker")
            // The Virtualization service's own report, when macOS writes one, comes a moment after the worker's.
            try await Task.sleep(for: .seconds(10))

            let day = try #require(ReportDay.interval(ReportDay.text(Date())))
            let switches = FakeReportSwitches(on: [
                .crashReports: since, .usageStatistics: day.start.addingTimeInterval(-3600),
            ])
            let posted = folder.appending(path: "posted")
            let reporter = Reporter(
                switches: switches, outbox: FileReportOutbox(folder: folder.appending(path: "Reports")),
                transport: FolderReportTransport(folder: posted, accepts: Set(ReportKind.allCases)), reports: reports,
                host: SystemHostFacts(), library: { try environment.listing() },
                audit: CommandLineAudit(environment: environment), hangs: FakeHangReports(),
                app: ReportApp(version: version, channel: .release), clock: SuspendingClock(),
                now: { day.end.addingTimeInterval(60) })
            await reporter.round()

            let files = try FileManager.default.contentsOfDirectory(at: posted, includingPropertiesForKeys: nil)
            let envelopes = try files.map { try ReportEnvelope.decode(Data(contentsOf: $0)) }
            let crash = try #require(envelopes.compactMap(\.crash).first { $0.process == .worker })
            #expect(crash.version == version)
            #expect(["EXC_BAD_ACCESS", "EXC_CRASH"].contains(crash.exception.type ?? ""), "\(crash.exception)")
            #expect(crash.exception.signal == "SIGSEGV", "\(crash.exception)")
            #expect(!crash.frames.isEmpty && crash.frames.allSatisfy { $0.offset >= 0 })
            if let virtualization = envelopes.compactMap(\.crash).first(where: { $0.process == .virtualization }) {
                print("macOS also reported the Virtualization service: \(virtualization.exception)")
            }
            let usage = try #require(envelopes.compactMap(\.usage).first { $0.day == ReportDay.text(day.start) })
            let debian = try #require(usage.systems.first { $0.system == .linux && $0.image == "debian-13" })
            #expect(debian.machines >= 1 && debian.starts >= 1, "\(usage)")
            #expect(usage.crashes.worker >= 1, "\(usage)")

            let terms = SystemHostFacts().personalTerms()
            let personal =
                [name, NSHomeDirectory(), NSUserName(), NSFullUserName(), hostName]
                + [terms.computerName, terms.localHostName].compactMap(\.self)
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                for term in personal where !term.isEmpty {
                    #expect(!text.contains(term), "\(file.lastPathComponent) holds \(term)")
                }
            }
            print("Sent \(envelopes.map(\.kind.rawValue).sorted()) from \(crashes.map(\.name))")
        }
    }
}
