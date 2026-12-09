import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The collector over osmatesd's requests, the unified log and the report folders, as the app and the command line
// compose it (ADR-0100).
// Serialized: run at once, its CPU-bound collections starve the supervisor's timing tests.
@Suite(.serialized, .timeLimit(.minutes(1))) struct DiagnosticsCollectorTests {
    static let date = Date(timeIntervalSince1970: 1_793_170_992)
    static let zone = TimeZone(identifier: "Asia/Ho_Chi_Minh") ?? .gmt
    static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "OSMatesDomainTests/Fixtures/Diagnostics")
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: 0x42, count: 60))
        .base64EncodedString()
    static let journalLine = "2026-10-28T07:00:00.000000+00:00 dev osmates-agent[312]: the agent could not read"

    let store = FakeMachineStore()
    // osmatesd's waits, and a collection's where a test gives it, count on this clock, which no test moves.
    let clock = ManualClock()
    let library: MachineLibrary
    let guest: FakeGuestAgent
    let control: FakeMachineControl
    let supervisor: VirtualMachineSupervisor
    let service: TracedService
    let logs = FakeSystemLog()
    let reports = FakeDiagnosticReports()
    let host = FakeHostFacts()
    let daemonLog = FakeDaemonLog("2026-10-28T07:00:00.000Z osmatesd[88] daemon notice: listening")
    let audit = FakeAuditService(
        entries: (1...3).map {
            AuditEntry(file: "000000000001-2026-10-28T00-00-00Z.jsonl", line: $0, text: #"{"seq":\#($0),"op":"start"}"#)
        },
        machines: [AuditedMachine(id: VirtualMachineID(), names: ["gone-box"], deleted: "2026-10-27")])
    // Bytes of output the next journal has, when not zero.
    let journalSize: Locked<Int>
    let jobs = FakeJobList([
        JobStatus(
            id: JobID(), kind: .execute, summary: "vm exec dev -- mysql -pXYZ", machine: "dev", state: .succeeded,
            output: [.standardOutput: 12], createdAt: date, updatedAt: date),
        JobStatus(
            id: JobID(), kind: .run, summary: "run dev -- deploy --token abc", machine: "dev", state: .failed,
            failure: ServiceFailure(explanation: Explanation(problem: "secret-failure-text")), createdAt: date,
            updatedAt: date),
    ])

    init() {
        library = .fake(store: store)
        let journalSize = Locked(0)
        self.journalSize = journalSize
        guest = FakeGuestAgent { command in
            switch command.arguments.first {
            case "journalctl" where journalSize.value > 0:
                GuestCommandResult(
                    exitCode: 0,
                    standardOutput: Data(String(repeating: "journal line\n", count: journalSize.value / 13).utf8))
            case "journalctl":
                GuestCommandResult(
                    exitCode: 0, standardOutput: Data("\(Self.journalLine)\n\(Self.png)\n".utf8))
            case "wevtutil.exe":
                GuestCommandResult(
                    exitCode: 0,
                    standardOutput: Data("Event[0]:\r\n  Event ID: 1074\r\n  Description: osmates-agent.exe\r\n".utf8))
            default:
                GuestCommandResult(exitCode: 1)
            }
        }
        control = FakeMachineControl(guest: guest)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [7]), processIdentifier: 88,
            version: "1.0", timing: VirtualMachineSupervisor.Timing(clock: clock))
        service = TracedService(supervisor)
    }

    func collector(bounds: DiagnosticsCollector.Bounds = Self.bounds) -> DiagnosticsCollector {
        DiagnosticsCollector(
            service: service, jobs: jobs, audit: audit, daemonLog: daemonLog, log: logs, reports: reports, host: host,
            app: AppFacts(
                build: AppBuild(version: "0.2.0", signature: "1a2b3c4d"), path: "/Applications/OSMates.app",
                channel: nil, agents: []),
            bounds: bounds)
    }

    static let bounds = DiagnosticsCollector.Bounds(
        answer: .seconds(2), log: .seconds(5), collection: .seconds(40), agent: .milliseconds(300),
        program: .seconds(3), guest: .seconds(8))

    // `dev` runs with a console, `idle` is stopped; the log, reports and trail have one of each.
    func world(console: String = "boot ok\n") async throws -> (dev: MachineConfiguration, idle: MachineConfiguration) {
        let dev = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let idle = try await supervisor.createMachine(
            MachineRequest(name: "idle", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(dev.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: dev.id)
        store.setConsole(console, of: dev.id)
        store.setConsole("idle console\n", of: idle.id)
        logs.add([
            entry(Self.date - 60, "storage", "Deleting /Users/tester/Library/Application Support/OSMates/x"),
            entry(
                Self.date - 2 * 3600, "worker", "Worker of dev (\(dev.id)), OSMates 0.2.0 (1a2b3c4d), virtualization"),
            entry(Self.date - 30, "xpc", "a link with data:image/png;base64,\(Self.png)"),
        ])
        for (folder, name, age) in [
            ("user", "com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips", 3600.0),
            ("user", "OSMatesWorker-2026-10-27-221501.ips", 7200),
            ("user", "TextEdit-2026-10-27-120000.ips", 100),
            ("system", "panic-full-2026-10-26-231329.0002.panic", 86400),
            ("system", "JetsamEvent-2026-10-23-172010.000.ips", 4 * 86400),
            ("system", "OSMatesWorker_2026-10-25-093533_Example-Mac.cpu_resource.diag", 3 * 86400),
        ] {
            let text = try String(contentsOf: Self.fixtures.appending(path: "\(folder)/\(name)"), encoding: .utf8)
            reports.add(
                name, in: DiagnosticReportFile.Folder(rawValue: folder) ?? .user, modified: Self.date - age, text: text)
        }
        return (dev, idle)
    }

    func entry(_ date: Date, _ category: String, _ message: String) -> SystemLogEntry {
        SystemLogEntry(
            date: date, process: "osmatesd", processID: 88, subsystem: "com.osmates.OSMates",
            category: category, level: "notice", message: message)
    }

    func request(machine: String? = "dev", parts: Set<DiagnosticsPart> = DiagnosticsPart.standard) throws
        -> DiagnosticsRequest
    {
        try DiagnosticsRequest(machine: machine, parts: parts, date: Self.date, timeZone: Self.zone)
    }

    func collect(_ request: DiagnosticsRequest, bounds: DiagnosticsCollector.Bounds = Self.bounds) async throws
        -> (ZipReader, DiagnosticsManifest)
    {
        let outcome = try await collector(bounds: bounds).collect(request) { _ in }
        let zip = try ZipReader(outcome.archive)
        let manifest = try JSONDecoder.diagnostics.decode(
            DiagnosticsManifest.self, from: Data(try #require(zip.text("manifest.json")).utf8))
        return (zip, manifest)
    }

    // No bound runs out, however long a busy Mac takes to answer.
    @Test func givesTheSameArchiveTwice() async throws {
        _ = try await world()
        var bounds = Self.bounds
        bounds.clock = clock
        // The first collection's guest programs record the agent's first answer.
        _ = try await collector(bounds: bounds).collect(try request()) { _ in }
        let first = try await collector(bounds: bounds).collect(try request()) { _ in }
        let second = try await collector(bounds: bounds).collect(try request()) { _ in }
        #expect(first.archive == second.archive)
        #expect(first.result.fileName == "OSMates-Diagnostics-2026-10-28-140312.zip")
    }

    // ADR-0100 point 9: a refused destination stays out of events.log; the refusal's reason and count go in.
    @Test func leavesRefusedDestinationsOutOfTheEvents() async throws {
        let (dev, _) = try await world()
        await supervisor.recordGuestEvent(
            .egressBlocked(
                EgressBlock(destination: "secret-host.example", port: 8443, transport: .tcp, reason: .noRule, count: 3)),
            for: dev.id, name: dev.name)
        let (zip, _) = try await collect(try request())
        let events = try #require(zip.text("events.log"))
        #expect(events.contains("refused: no rule allows it (3 times)"), "\(events)")
        #expect(!events.contains("secret-host") && !events.contains("8443"), "\(events)")
    }

    @Test func writesItsEntriesInOrder() async throws {
        let (dev, idle) = try await world()
        let (zip, manifest) = try await collect(try request())
        let names = zip.entries.map { String($0.name.drop { $0 != "/" }.dropFirst()) }
        #expect(
            names == [
                "manifest.json", "versions.json", "osmatesd.json", "events.log", "logs/osmates.log",
                "logs/virtualization.log", "logs/kernel.log", "logs/sparkle.log",
                "reports/crash-com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips",
                "reports/crash-OSMatesWorker-2026-10-27-221501.ips",
                "reports/resource-OSMatesWorker-2026-10-25-093255.txt", "reports/panic-2026-10-26-231329.json",
                "reports/memory-2026-10-23-172010.json", "machines/\(dev.id)/machine.json",
                "machines/\(dev.id)/console.log", "machines/\(dev.id)/guest.log", "machines/\(idle.id)/machine.json",
                "machines/\(idle.id)/console.log",
            ])
        #expect(zip.entries.allSatisfy { $0.name.hasPrefix("OSMates-Diagnostics-2026-10-28-140312/") })
        #expect(manifest.entries.map(\.path) == Array(names.dropFirst()))
        #expect(manifest.leftOut.isEmpty, "\(manifest.leftOut)")
        #expect(manifest.namesKnown && manifest.osmatesd.hasPrefix("answered"))
        let log = try #require(zip.text("logs/osmates.log"))
        #expect(log.contains("Worker of machine-1 (\(dev.id))"), "\(log)")
        #expect(!log.contains("/Users/tester") && log.contains("~/Library/Application Support/OSMates/x"))
    }

    @Test func plansARowPerPart() async throws {
        _ = try await world()
        let plan = await collector().plan(try request(machine: "idle"))
        #expect(plan.rows.map(\.part) == DiagnosticsPart.allCases)
        #expect(plan.machines.map(\.name) == ["dev", "idle"] && plan.machines.map(\.runs) == [true, false])
        #expect(plan.row(.guest)?.isAvailable == false && plan.row(.guest)?.reason == "idle is not running")
        #expect(plan.row(.panics)?.isAvailable == true && plan.namesKnown)
        #expect(logs.asked.isEmpty && reports.reads.isEmpty, "the plan reads no log and no report")

        host.isAdministrator = false
        reports.refuse(.system, because: "Permission denied")
        let standard = await collector().plan(try request())
        #expect(standard.row(.panics)?.isAvailable == false)
        #expect(standard.row(.panics)?.reason == "needs an administrator account")
        #expect(standard.row(.logs)?.reason == "the rest needs an administrator account")
        #expect(standard.row(.logs)?.detail == "osmatesd's own log; the running workers' own logs come with Machines")
        #expect(standard.row(.guest)?.isAvailable == true)
    }

    @Test func takesOsmatesdsOwnLogWhenTheAccountCannotReadTheUnifiedLog() async throws {
        let (dev, _) = try await world()
        logs.script = .refuses(.notAdministrator("Must be admin to run 'show' command"))
        let (zip, manifest) = try await collect(try request())
        #expect(zip.text("logs/osmatesd.log")?.contains("listening") == true)
        #expect(zip.text("machines/\(dev.id)/worker.log") != nil)
        #expect(zip.text("logs/osmates.log") == nil)
        #expect(manifest.leftOut.contains { $0.what == "the unified log" && $0.why.contains("administrator") })
        #expect(daemonLog.asked == [Self.date - 24 * 3600])
    }

    @Test func takesOsmatesdsOwnLogWithoutTheWorkersWhenMachinesAreOff() async throws {
        _ = try await world()
        logs.script = .refuses(.notAdministrator("Must be admin to run 'show' command"))
        let (zip, manifest) = try await collect(try request(parts: DiagnosticsPart.standard.subtracting([.machines])))
        #expect(zip.text("logs/osmatesd.log")?.contains("listening") == true)
        #expect(zip.entries.allSatisfy { !$0.name.hasSuffix("/worker.log") })
        #expect(
            manifest.leftOut.contains {
                $0.what == "the unified log" && $0.why.hasSuffix("osmatesd's own log is in instead")
            }, "\(manifest.leftOut)")
    }

    @Test func keepsTheNewerWindowsWhenAnOlderOneFails() async throws {
        _ = try await world()
        logs.script = .failsAfter(calls: 1, .failed("log show exited 1: no store"))
        let (zip, manifest) = try await collect(try request())
        #expect(manifest.logsWholeSince == Self.date - 3600)
        let before = "the unified log before \(DiagnosticsJSON.timestamp(Self.date - 3600))"
        #expect(manifest.leftOut == [DiagnosticsLeftOut(before, why: "log show exited 1: no store")])
        #expect(zip.text("logs/osmates.log")?.contains("Deleting") == true)
        #expect(zip.text("logs/osmates.log")?.contains("Worker of") == false)
        #expect(zip.text("logs/osmatesd.log") == nil, "the newer windows were read")
    }

    @Test func saysFromWhenTheLogIsWhole() async throws {
        _ = try await world()
        logs.script = .timesOutAfter(calls: 1)
        let (zip, manifest) = try await collect(try request())
        #expect(manifest.logsWholeSince == Self.date - 3600)
        #expect(zip.text("logs/osmates.log")?.contains("Deleting") == true)
        #expect(zip.text("logs/osmates.log")?.contains("Worker of") == false, "the older window ran out")
    }

    @Test func escapesTheConsole() async throws {
        let (dev, _) = try await world(console: "boot\u{1B}[0m ok\u{07}\u{0}lone\rcr\r\nnext\n")
        let (zip, _) = try await collect(try request())
        let console = try #require(zip.text("machines/\(dev.id)/console.log"))
        #expect(console.contains("boot\\u{1b}[0m ok\\u{7}\\u{0}lone\\u{d}cr\nnext"), "\(console)")
        #expect(console.unicodeScalars.allSatisfy { $0.value >= 0x20 || $0 == "\n" })
        #expect(store.consoleReads.contains(.init(machine: dev.id, limit: 1 << 20)))
    }

    @Test func keepsJobsByTheirFieldsOnly() async throws {
        _ = try await world()
        let (zip, _) = try await collect(try request())
        let daemon = try #require(zip.text("osmatesd.json"))
        for secret in ["-pXYZ", "mysql", "deploy", "--token", "secret-failure-text"] {
            #expect(!daemon.contains(secret), "\(secret)")
        }
        #expect(daemon.contains(#""kind" : "exec""#) && daemon.contains(#""state" : "failed""#))
        #expect(daemon.contains(#""stdoutBytes" : 12"#))
    }

    // Deleted machines' names from the trail, the guest's host name, guest accounts, shares, workspaces and snapshots.
    @Test func hidesEveryNameItKnows() async throws {
        _ = try await world()
        guest.hostname = "bluebird"
        var dev = try await library.machine(named: "dev")
        dev.account = GuestAccount(user: "linh")
        dev.shares = [SharedFolder(name: "site", folder: URL(filePath: "/Users/tester/Code/acme-site"))]
        dev.workspace = WorkspaceRecord(
            folder: "/Users/tester/Work/payroll", guestPath: "/home/linh/payroll", isGitWorkTree: false, files: 1,
            bytes: 1)
        try await store.update(dev)
        let snapshot = try await supervisor.createSnapshot(of: "idle", named: "before-upgrade", includingMemory: false)
        let line =
            "gone-box was deleted; ping bluebird.local; linh signed in; shared /Users/tester/Code/acme-site/src; "
            + "pushed /Users/tester/Work/payroll/a; reverted to before-upgrade"
        logs.add([entry(Self.date - 10, "names", line)])
        let (hidden, _) = try await collect(try request())
        let log = try #require(hidden.text("logs/osmates.log"))
        #expect(
            log.contains(
                "machine-3 was deleted; ping machine-1.local; <guest-user> signed in; shared <folder-1>/src; "
                    + "pushed <folder-2>/a; reverted to snapshot \(snapshot.id.uuidString)"), "\(log)")
        for name in ["gone-box", "bluebird", "linh", "acme-site", "payroll", "before-upgrade"] {
            #expect(hidden.entries.allSatisfy { !$0.text.contains(name) }, "\(name)")
        }
        let kept = try DiagnosticsRequest(
            machine: "dev", hidesPersonalDetails: false, date: Self.date, timeZone: Self.zone)
        let (shown, _) = try await collect(kept)
        #expect(shown.text("logs/osmates.log")?.contains(line) == true)
    }

    @Test func runsTheAgentsJournalOnLinux() async throws {
        let (dev, _) = try await world()
        let (zip, _) = try await collect(try request())
        let command = try #require(guest.commands.last)
        #expect(command.arguments == DiagnosticsCollector.journal)
        #expect(
            DiagnosticsCollector.journal.joined(separator: " ")
                == "journalctl --no-pager --quiet --output=short-iso-precise --lines=500 "
                + "_SYSTEMD_UNIT=osmates-agent.service SYSLOG_IDENTIFIER=osmates-agent + _PID=1 "
                + "UNIT=osmates-agent.service + COREDUMP_UNIT=osmates-agent.service")
        #expect(command.timeout == Self.bounds.program)
        let log = try #require(zip.text("machines/\(dev.id)/guest.log"))
        #expect(log.contains("machine-1 osmates-agent[312]: the agent could not read"), "\(log)")
        journalSize.withLock { $0 = 400 << 10 }
        let (long, _) = try await collect(try request())
        let cut = try #require(long.text("machines/\(dev.id)/guest.log"))
        #expect(cut.utf8.count <= 256 << 10 && cut.utf8.count > 200 << 10, "the program's 256 KiB")
    }

    @Test func queriesWindowsSystemLog() async throws {
        let (dev, _) = try await world()
        var windows = try await library.machine(named: "dev")
        windows.operatingSystem = .windows
        try await store.update(windows)
        let (zip, _) = try await collect(try request())
        #expect(
            guest.commands.suffix(3).map(\.arguments)
                == DiagnosticsCollector.windowsQueries.map {
                    DiagnosticsCollector.windowsArguments(query: $0.query, count: $0.count)
                })
        #expect(guest.commands.last?.arguments.contains { $0.hasPrefix("/l:") } == false)
        let log = try #require(zip.text("machines/\(dev.id)/guest.log"))
        #expect(log.contains("== Kernel-Power 41, BugCheck 1001, EventLog 6008 and User32 1074, newest 30 =="))
        #expect(log.contains("== Service Control Manager 7031 and 7034, newest 20 =="))
        #expect(log.contains("Event ID: 1074") && !log.contains("\r"))
    }

    @Test func readsTheEndOfTheMacAgentsLog() async throws {
        let (dev, _) = try await world()
        var mac = try await library.machine(named: "dev")
        mac.operatingSystem = .macOS
        try await store.update(mac)
        try await guest.write(
            GuestFileWrite(
                path: DiagnosticsCollector.agentLog, offset: 0, data: Data("old\nagent error\n".utf8), truncates: true))
        let (zip, _) = try await collect(try request())
        #expect(zip.text("machines/\(dev.id)/guest.log")?.contains("agent error") == true)
    }

    @Test func saysWhenTheGuestKeepsNoLog() async throws {
        let (dev, _) = try await world()
        let path = "machines/\(dev.id)/guest.log"
        guest.refuseToStart("journalctl", because: "cannot start journalctl: No such file or directory")
        let (openRC, _) = try await collect(try request())
        #expect(openRC.text(path)?.hasSuffix("OpenRC keeps no log of the agent.") == true, "\(openRC.text(path) ?? "")")
        var mac = try await library.machine(named: "dev")
        mac.operatingSystem = .macOS
        try await store.update(mac)
        let (absent, _) = try await collect(try request())
        #expect(absent.text(path) == "/var/log/osmates-agent.log is not there: the agent has written no error.")
        try await guest.write(
            GuestFileWrite(path: DiagnosticsCollector.agentLog, offset: 0, data: Data(), truncates: true))
        let (empty, _) = try await collect(try request())
        #expect(empty.text(path) == "/var/log/osmates-agent.log is empty: the agent has written no error.")
    }

    // The agent's error is the guest's text: cut short, and checked as every manifest string is.
    @Test func keepsTheManifestWhenTheGuestsErrorLooksLikeAnImage() async throws {
        let (dev, _) = try await world()
        var windows = try await library.machine(named: "dev")
        windows.operatingSystem = .windows
        try await store.update(windows)
        let path = "machines/\(dev.id)/guest.log"
        guest.refuseToStart("wevtutil.exe", because: "cannot start: " + String(repeating: "x", count: 500))
        let (_, long) = try await collect(try request())
        let why = try #require(long.leftOut.first { $0.what == path }?.why)
        #expect(why.count <= GuestText.maximumReason && why.hasSuffix("…"))
        guest.refuseToStart("wevtutil.exe", because: "<svg onload=alert(1)>")
        let (zip, manifest) = try await collect(try request())
        #expect(manifest.leftOut.contains { $0.what == path && $0.why == "[left out: looked like SVG]" })
        #expect(zip.entries.allSatisfy { !$0.text.lowercased().contains("<svg") })
    }

    @Test func leavesTheGuestOutWhenItsAgentIsSilent() async throws {
        let (dev, _) = try await world()
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(40), quietFor: .seconds(40), answeredSinceStart: true)
        let (zip, manifest) = try await collect(try request())
        #expect(zip.text("machines/\(dev.id)/guest.log") == nil)
        #expect(
            manifest.leftOut.contains {
                $0.what == "machines/\(dev.id)/guest.log" && $0.why.contains("did not answer")
            }, "\(manifest.leftOut)")
    }

    @Test func addsAgentActivityOnlyWhenAsked() async throws {
        _ = try await world()
        let (without, _) = try await collect(try request())
        #expect(without.text("audit.jsonl") == nil && audit.queries.isEmpty)
        let (with, _) = try await collect(try request(parts: DiagnosticsPart.standard.union([.audit])))
        let lines = try #require(with.text("audit.jsonl")).split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines.allSatisfy { $0.contains(#""file":"000000000001-2026-10-28T00-00-00Z.jsonl""#) })
        #expect(lines.first?.contains(#""line":1"#) == true)
        #expect(audit.queries.first?.machine == "dev" && audit.queries.first?.since == Self.date - 24 * 3600)
    }

    @Test func leavesOutWhatOsmatesdServesWhenItDoesNotAnswer() async throws {
        _ = try await world()
        service.statusScript = .hangs
        var bounds = Self.bounds
        bounds.answer = .milliseconds(200)
        let (zip, manifest) = try await collect(try request(), bounds: bounds)
        #expect(!manifest.namesKnown && manifest.osmatesd.contains("did not answer"))
        #expect(zip.entries.allSatisfy { !$0.name.contains("/machines/") && !$0.name.hasSuffix("events.log") })
        #expect(zip.text("logs/osmates.log") != nil && zip.text("reports/panic-2026-10-26-231329.json") != nil)
        #expect(manifest.leftOut.contains { $0.why.contains("osmatesd did not answer") })
        #expect(zip.text("logs/osmates.log")?.contains("Worker of dev") == true, "names are not known")
        let plan = await collector(bounds: bounds).plan(try request())
        #expect(!plan.namesKnown && plan.row(.machines)?.reason == "osmatesd does not answer")

        let other = ServiceIdentity(
            build: AppBuild(version: "0.1.0", signature: "ffff"), application: "/Applications/OSMates.app",
            processIdentifier: 1, phase: .serving)
        service.statusScript = .fails(.otherBuild(other))
        let (_, otherBuild) = try await collect(try request(), bounds: bounds)
        #expect(otherBuild.osmatesd.contains("another build") && !otherBuild.namesKnown)
    }

    // Status answers and the listing does not: no machine is named, so hiding cannot take their names out.
    @Test func aListingThatFailsLeavesTheNamesUnknown() async throws {
        _ = try await world()
        service.delay("library", by: .seconds(30))
        var bounds = Self.bounds
        bounds.answer = .milliseconds(300)
        let plan = await collector(bounds: bounds).plan(try request())
        #expect(plan.osmatesd.answered && plan.machines.isEmpty && !plan.namesKnown)
        let (_, manifest) = try await collect(try request(), bounds: bounds)
        #expect(manifest.osmatesd.hasPrefix("answered") && !manifest.namesKnown)
        #expect(manifest.leftOut.contains { $0.what == "the library" })
    }

    @Test func replacesImageLinesAndCountsThem() async throws {
        _ = try await world()
        let (zip, manifest) = try await collect(try request())
        #expect(manifest.replaced["PNG"] == 2, "\(manifest.replaced)")
        #expect(zip.text("logs/osmates.log")?.contains("[line left out: looked like PNG]") == true)
        #expect(zip.entries.allSatisfy { !$0.text.contains(Self.png) })
    }

    // MARK: - Bounds

    // An entry's bytes in the archive: its deflated text and both headers, each with the whole name.
    static func archived(_ entry: ZipReader.Entry) -> Int {
        entry.stored + 30 + 46 + 2 * entry.name.utf8.count
    }

    // Below 2 MiB the manifest's room is an eighth of the bound.
    static func bound(leaving budget: Int) -> Int {
        budget * 8 / 7
    }

    static func noise(_ count: Int) -> [String] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in
            (0..<8).map { _ in String(UInt64.random(in: 0...UInt64.max, using: &generator), radix: 36) }
                .joined(separator: " ")
        }
    }

    // 5,000 random log lines and 128 KiB of a random console for `idle`, which deflate little; no guest programs.
    func noisyWorld() async throws -> (idle: MachineConfiguration, request: DiagnosticsRequest) {
        let (_, idle) = try await world()
        logs.add(Self.noise(1000).enumerated().map { entry(Self.date - Double($0.offset), "noise", $0.element) })
        store.setConsole(Self.noise(300).joined(separator: "\n"), of: idle.id)
        return (idle, try request(parts: DiagnosticsPart.standard.subtracting([.guest])))
    }

    static let reportsOldestFirst = [
        "reports/memory-2026-10-23-172010.json", "reports/resource-OSMatesWorker-2026-10-25-093255.txt",
        "reports/panic-2026-10-26-231329.json", "reports/crash-OSMatesWorker-2026-10-27-221501.ips",
        "reports/crash-com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips",
    ]

    @Test func halvesOsmatesLogFirst() async throws {
        let (_, request) = try await noisyWorld()
        let (whole, _) = try await collect(request)
        let log = try #require(whole.entries.first { $0.name.hasSuffix("/logs/osmates.log") })
        let others = whole.entries.filter { !$0.name.hasSuffix("/manifest.json") && $0.name != log.name }
            .reduce(DiagnosticsArchive.endRecordSize) { $0 + Self.archived($1) }
        var bounds = Self.bounds
        bounds.deflated = Self.bound(leaving: others + Self.archived(log) * 3 / 4)
        let outcome = try await collector(bounds: bounds).collect(request) { _ in }
        let manifest = try JSONDecoder.diagnostics.decode(
            DiagnosticsManifest.self,
            from: Data(try #require(try ZipReader(outcome.archive).text("manifest.json")).utf8))
        #expect(outcome.archive.count <= bounds.deflated)
        #expect(manifest.entries.first { $0.path == "logs/osmates.log" }?.cut?.hasPrefix("its older half") == true)
        #expect(manifest.leftOut.isEmpty, "only the halving was needed: \(manifest.leftOut)")
    }

    @Test func dropsReportsOldestFirstThenOtherMachinesConsoles() async throws {
        let (idle, request) = try await noisyWorld()
        let (whole, _) = try await collect(request)
        let log = try #require(whole.entries.first { $0.name.hasSuffix("/logs/osmates.log") })
        let others = whole.entries.filter { !$0.name.hasSuffix("/manifest.json") && $0.name != log.name }
            .reduce(DiagnosticsArchive.endRecordSize) { $0 + Self.archived($1) }
        var halving = Self.bounds
        halving.deflated = Self.bound(leaving: others + Self.archived(log) * 3 / 4)
        let (halved, _) = try await collect(request, bounds: halving)
        let half = try #require(halved.entries.first { $0.name.hasSuffix("/logs/osmates.log") })
        let reports = whole.entries.filter { $0.name.contains("/reports/") }.reduce(0) { $0 + Self.archived($1) }
        let console = try #require(whole.entries.first { $0.name.hasSuffix("/machines/\(idle.id)/console.log") })
        var bounds = Self.bounds
        bounds.deflated = Self.bound(leaving: others + Self.archived(half) - reports - Self.archived(console) / 2)
        let outcome = try await collector(bounds: bounds).collect(request) { _ in }
        let manifest = try JSONDecoder.diagnostics.decode(
            DiagnosticsManifest.self,
            from: Data(try #require(try ZipReader(outcome.archive).text("manifest.json")).utf8))
        #expect(outcome.archive.count <= bounds.deflated)
        #expect(manifest.leftOut.map(\.what) == Self.reportsOldestFirst + ["machines/\(idle.id)/console.log"])
        #expect(
            manifest.leftOut.allSatisfy {
                $0.why.hasPrefix("the archive keeps within") && !$0.why.hasSuffix("unpacked")
            })
        #expect(manifest.entries.first { $0.path == "logs/osmates.log" }?.cut?.hasPrefix("its older half") == true)
    }

    @Test func holdsTheUnpackedBoundToo() async throws {
        let (idle, request) = try await noisyWorld()
        let (whole, _) = try await collect(request)
        let essentials: Set<String> = ["versions.json", "osmatesd.json"]
        let path = { (entry: ZipReader.Entry) in String(entry.name.drop { $0 != "/" }.dropFirst()) }
        var bounds = Self.bounds
        bounds.size = (256 << 10) + whole.entries.filter { essentials.contains(path($0)) }.reduce(1) { $0 + $1.size }
        let (_, manifest) = try await collect(request, bounds: bounds)
        #expect(essentials.isSubset(of: manifest.entries.map(\.path)))
        #expect(manifest.entries.allSatisfy { essentials.contains($0.path) || $0.bytes == 0 }, "\(manifest.entries)")
        #expect(
            Array(manifest.leftOut.map(\.what).prefix(6))
                == Self.reportsOldestFirst + ["machines/\(idle.id)/console.log"])
        #expect(manifest.leftOut.allSatisfy { $0.why.hasSuffix(" unpacked") }, "\(manifest.leftOut)")
    }

    @Test func endsBetweenStepsWhenCancelled() async throws {
        _ = try await world()
        logs.script = .hangs
        let collector = collector()
        let request = try request()
        let task = Task { try await collector.collect(request) { _ in } }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    static let ranOut = "the collection ran out of its \(Duration.seconds(2).spoken)"

    @Test func endsTheLogsReadWithTheCollection() async throws {
        _ = try await world()
        logs.script = .hangs
        var bounds = Self.bounds
        bounds.collection = .seconds(2)
        let started = ContinuousClock.now
        let (zip, manifest) = try await collect(try request(), bounds: bounds)
        #expect(ContinuousClock.now - started < .seconds(4))
        #expect(
            manifest.leftOut.contains { $0.what.hasPrefix("the unified log before") && $0.why == Self.ranOut },
            "\(manifest.leftOut)")
        #expect(manifest.leftOut.contains { $0.what.hasPrefix("guest") && $0.why == Self.ranOut })
        #expect(zip.text("versions.json") != nil && zip.text("osmatesd.json") != nil)
    }

    @Test func endsEachRequestWithTheCollection() async throws {
        let (dev, idle) = try await world()
        service.delay("info", by: .milliseconds(1200))
        var bounds = Self.bounds
        bounds.collection = .seconds(2)
        let started = ContinuousClock.now
        let (zip, manifest) = try await collect(try request(), bounds: bounds)
        #expect(ContinuousClock.now - started < .seconds(4))
        #expect(zip.text("machines/\(dev.id)/machine.json") != nil)
        #expect(
            manifest.leftOut.contains { $0.what == "machines/\(idle.id)/machine.json" && $0.why == Self.ranOut },
            "\(manifest.leftOut)")
        #expect(manifest.leftOut.contains { $0.what == "osmatesd.json's jobs" && $0.why == Self.ranOut })
    }

    // A 9 MB logd report was named as left out, as if one of OSMates' were missing. A resource report is
    // read up to its first MiB, which decides whose it is (ADR-0100 point 5).
    @Test func readsTheFirstMiBOfALargeResourceReport() async throws {
        _ = try await world()
        let fixture = try String(
            contentsOf: Self.fixtures.appending(
                path: "system/OSMatesWorker_2026-10-25-093533_Example-Mac.cpu_resource.diag"), encoding: .utf8)
        func large(_ report: String) -> String {
            var text = report
            while text.utf8.count < 5 << 20 {
                text += "\n  12 ???  frame of a long heaviest stack"
            }
            return text
        }
        let foreign = fixture.replacingOccurrences(of: "com.osmates.OSMates.Worker", with: "com.apple.logd")
            .replacingOccurrences(of: "OSMatesWorker", with: "logd")
        reports.add(
            "logd_2026-10-28-211408_Example-Mac.diag", in: .system, modified: Self.date - 600, text: large(foreign))
        let own = fixture.replacingOccurrences(of: "2026-10-25 09:32:55.022", with: "2026-10-28 13:00:00.000")
        reports.add(
            "OSMatesWorker_2026-10-28-130300_Example-Mac.cpu_resource.diag", in: .system, modified: Self.date - 300,
            text: large(own))

        let (zip, manifest) = try await collect(try request())
        #expect(manifest.leftOut.isEmpty, "\(manifest.leftOut)")
        let path = "reports/resource-OSMatesWorker-2026-10-28-130000.txt"
        let kept = try #require(zip.text(path), "\(zip.entries.map(\.name))")
        #expect(kept.utf8.count <= (1 << 20) + 64)
        #expect(kept.contains("long heaviest stack\n[cut: the report goes on past 1 MiB]"), "\(kept.suffix(200))")
        #expect(manifest.entries.first { $0.path == path }?.cut == "cut to its first MiB")
        #expect(zip.entries.allSatisfy { !$0.name.contains("logd") })
    }

    // A crash or panic report parses as a whole: one over 4 MiB is named as left out, never cut (ADR-0100 point 5).
    @Test func leavesOutACrashOrPanicReportOver4MiB() async throws {
        _ = try await world()
        for (folder, name, fixture) in [
            ("user", "OSMatesWorker-2026-10-28-120000.ips", "OSMatesWorker-2026-10-27-221501.ips"),
            ("system", "panic-full-2026-10-28-120000.0002.panic", "panic-full-2026-10-26-231329.0002.panic"),
        ] {
            let text = try String(contentsOf: Self.fixtures.appending(path: "\(folder)/\(fixture)"), encoding: .utf8)
            reports.add(
                name, in: DiagnosticReportFile.Folder(rawValue: folder) ?? .user, modified: Self.date - 60,
                text: text + String(repeating: " ", count: DiagnosticsCollector.Cap.report))
        }

        let (zip, manifest) = try await collect(try request())
        let changed = DiagnosticsJSON.timestamp(Self.date - 60)
        #expect(
            manifest.leftOut.map(\.what) == ["a crash report changed \(changed)", "a panic report changed \(changed)"])
        #expect(manifest.leftOut.allSatisfy { $0.why.contains("File too large") }, "\(manifest.leftOut)")
        let kept = zip.entries.map(\.name).filter { $0.contains("/reports/") }
        #expect(kept.count == Self.reportsOldestFirst.count, "\(kept)")
    }

    @Test func readsOnlyReportFilesAndTheConsolesEnd() async throws {
        let (dev, idle) = try await world()
        let (zip, _) = try await collect(try request())
        #expect(reports.reads.allSatisfy { $0.hasPrefix("user/") || $0.hasPrefix("system/") })
        #expect(
            Set(store.consoleReads) == [
                .init(machine: dev.id, limit: 1 << 20), .init(machine: idle.id, limit: 128 << 10),
            ])
        let asked = Set(service.calls)
        #expect(
            asked.isSubset(of: ["status", "library", "info", "events", "log", "waitForGuestAgent", "guest"]), "\(asked)"
        )
        for never in ["thumbnail", "screen", "disk.img", "suspended", "ssh", "workspace", "tpm", "nvram", "user-data"] {
            #expect(zip.entries.allSatisfy { !$0.name.lowercased().contains(never) }, "\(never)")
        }
    }
}

extension JSONDecoder {
    static var diagnostics: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: text))
            }
            return date
        }
        return decoder
    }
}
