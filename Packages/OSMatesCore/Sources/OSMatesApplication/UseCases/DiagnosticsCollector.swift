import Foundation
import OSMatesDomain

// Gathers diagnostics in the process that asks, the app or `osmates diagnostics`, from the unified log, the report
// folders and requests the app and the person already make of osmatesd (ADR-0100). Nothing here asks which client it
// runs in, so the same request over the same sources gives the same archive.
public struct DiagnosticsCollector: Sendable {
    public struct Bounds: Sendable {
        public var answer: Duration
        public var log: Duration
        public var collection: Duration
        public var agent: Duration
        public var program: Duration
        public var guest: Duration
        // The archive's, deflated and whole.
        public var deflated: Int
        public var size: Int
        // What the durations count on: the suspending clock, which stands still while the Mac sleeps (ADR-0109), or one
        // a test moves.
        public var clock: any Clock<Duration>

        public init(
            answer: Duration = .seconds(10), log: Duration = .seconds(120), collection: Duration = .seconds(180),
            agent: Duration = .seconds(5), program: Duration = .seconds(10), guest: Duration = .seconds(30),
            deflated: Int = DiagnosticsArchive.maximumDeflated, size: Int = DiagnosticsArchive.maximumSize,
            clock: any Clock<Duration> = SuspendingClock()
        ) {
            self.answer = answer
            self.log = log
            self.collection = collection
            self.agent = agent
            self.program = program
            self.guest = guest
            self.deflated = deflated
            self.size = size
            self.clock = clock
        }
    }

    // ADR-0100 point 12.
    public enum Cap {
        public static let osmatesLog = 24 << 20
        public static let virtualizationLog = 2 << 20
        public static let smallLog = 1 << 20
        public static let report = 4 << 20
        public static let reducedReport = 2 << 20
        public static let events = 1 << 20
        public static let workerLog = 1 << 20
        public static let guestLog = 512 << 10
        public static let audit = 4 << 20
        public static let chosenConsole = 1 << 20
        public static let otherConsole = 128 << 10
        // Room left in the 20 MiB for the manifest.
        public static let manifestRoom = 256 << 10
    }

    public static let reportDays = Duration.seconds(7 * 24 * 3600)
    public static let agentLog = "/var/log/osmates-agent.log"

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let audit: any AuditService
    private let daemonLog: any DaemonLog
    private let log: any SystemLogReader
    private let reports: any DiagnosticReports
    private let host: any HostFacts
    private let app: AppFacts
    private let bounds: Bounds
    private let now: @Sendable () -> SuspendingClock.Instant

    public init(
        service: any VirtualMachineService, jobs: any JobService, audit: any AuditService, daemonLog: any DaemonLog,
        log: any SystemLogReader, reports: any DiagnosticReports, host: any HostFacts, app: AppFacts,
        bounds: Bounds = Bounds()
    ) {
        self.service = service
        self.jobs = jobs
        self.audit = audit
        self.daemonLog = daemonLog
        self.log = log
        self.reports = reports
        self.host = host
        self.app = app
        self.bounds = bounds
        now = suspendingInstants(on: bounds.clock)
    }

    // MARK: - The plan

    // What the sheet and `--list` show; it reads no log and no report.
    public func plan(_ request: DiagnosticsRequest) async -> DiagnosticsPlan {
        let (answer, _) = await daemon()
        let facts = host.facts()
        var machines: [DiagnosticsPlan.Machine] = []
        // Status alone names no machine, so hiding could not take their names out.
        var listed = false
        var statuses: [VirtualMachineStatus] = []
        if answer.answered, let listing = try? await ask({ [service] in try await service.library() }) {
            listed = true
            statuses = Self.libraryMachines(listing).map(\.status)
            machines = statuses.map {
                DiagnosticsPlan.Machine(id: $0.id, name: $0.name, runs: $0.state == .running)
            }
        }
        let chosen = request.machine.flatMap { name in
            MachineReference(name).resolve(statuses).flatMap { status in machines.first { $0.id == status.id } }
        }
        let since = reportsStart(request)
        let listing = reports.list(changedSince: since)
        let count = { (kind: DiagnosticReport.Kind) in listing.files.count { Self.kind(of: $0) == kind } }
        let systemReadable = listing.unreadable[.system] == nil
        let admin = facts.isAdministrator
        let unanswered = "osmatesd does not answer"
        let day = since.formatted(.dateTime.day().month(.abbreviated))
        var rows: [DiagnosticsPlan.Row] = [
            admin
                ? .init(
                    part: .logs, isAvailable: true,
                    detail:
                        "OSMates' processes, Sparkle, Apple Virtualization's errors and the kernel's lines on OSMates")
                : .init(
                    part: .logs, isAvailable: answer.answered,
                    detail: "osmatesd's own log; the running workers' own logs come with Machines",
                    reason: answer.answered ? "the rest needs an administrator account" : unanswered),
            .init(
                part: .reports, isAvailable: true,
                detail: "\(count(.crash)) crash and \(count(.resource)) resource reports since \(day) to look through",
                reason: systemReadable ? nil : "the system's reports need an administrator account"),
            .init(
                part: .panics, isAvailable: systemReadable,
                detail: "\(count(.panic)) panic and \(count(.memory)) memory reports since \(day), reduced",
                reason: systemReadable ? nil : "needs an administrator account"),
            .init(
                part: .machines, isAvailable: answer.answered,
                detail: "\(machines.count) machines: settings, the end of each console, and events",
                reason: answer.answered ? nil : unanswered),
        ]
        let guestReason: String? =
            if !answer.answered { unanswered } else if let chosen {
                chosen.runs ? nil : "\(chosen.name) is not running"
            } else { "choose a machine that runs" }
        rows.append(
            .init(
                part: .guest, isAvailable: guestReason == nil,
                detail: chosen.map { "\($0.name)'s guest agent log and system events" } ?? "a running machine's",
                reason: guestReason))
        rows.append(
            .init(
                part: .audit, isAvailable: answer.answered,
                detail: "what agents, the app and the command line did, from the audit trail",
                reason: answer.answered ? nil : unanswered))
        return DiagnosticsPlan(rows: rows, machines: machines, osmatesd: answer, namesKnown: listed)
    }

    // MARK: - The collection

    public func collect(_ request: DiagnosticsRequest, progress: @Sendable (DiagnosticsStep) -> Void) async throws
        -> DiagnosticsOutcome
    {
        let deadline = now() + bounds.collection
        var gathered = Gathered()
        progress(.askingDaemon)
        try await askDaemon(request, by: deadline, into: &gathered)
        let steps: [(DiagnosticsStep, Bool, String)] = [
            (.readingLog, request.parts.contains(.logs), "logs"),
            (.readingReports, !request.parts.isDisjoint(with: [.reports, .panics]), "reports"),
            (.readingMachines, request.parts.contains(.machines) && gathered.answered, "machines"),
            (.readingGuest(request.machine ?? ""), request.parts.contains(.guest) && gathered.answered, "guest logs"),
            (.readingAudit, request.parts.contains(.audit) && gathered.answered, "audit.jsonl"),
        ]
        for (step, runs, what) in steps where runs {
            try Task.checkCancellation()
            guard now() < deadline else {
                gathered.leftOut.append(DiagnosticsLeftOut(what, why: outOfTime.description))
                continue
            }
            progress(step)
            switch step {
            case .readingLog: await readLogs(request, by: deadline, into: &gathered)
            case .readingReports: readReports(request, into: &gathered)
            case .readingMachines: await readMachines(request, by: deadline, into: &gathered)
            case .readingGuest: await readGuest(request, by: deadline, into: &gathered)
            case .readingAudit: await readAudit(request, by: deadline, into: &gathered)
            default: break
            }
        }
        if !gathered.answered {
            gathered.leftOut.append(
                DiagnosticsLeftOut(
                    "jobs, creations, events, machines, guest logs, osmatesd's and the workers' own logs and the audit "
                        + "trail", why: "osmatesd \(gathered.daemon)"))
        }
        try Task.checkCancellation()
        progress(.writing)
        let outcome = try compose(request, gathered)
        // A cancel while the archive was put together writes nothing either.
        try Task.checkCancellation()
        return outcome
    }

    // A collection ends within `bounds.collection`: each request, the log's read and the guest's programs end by then,
    // and what was not read by then is named (ADR-0100 point 12).
    struct OutOfTime: Error, CustomStringConvertible {
        var collection: Duration

        var description: String { "the collection ran out of its \(collection.spoken)" }
    }

    private var outOfTime: OutOfTime { OutOfTime(collection: bounds.collection) }

    // What the steps found, before the archive's redaction runs over it in archive order.
    struct Gathered {
        var daemon = DaemonAnswer.notAnswering("not asked")
        var status: ServiceStatus?
        var listing: LibraryListing?
        var infos: [VirtualMachineID: MachineInfo] = [:]
        var trail: [AuditedMachine] = []
        var jobs: [JobStatus] = []
        var streams: [SystemLogEntry.Stream: [String]] = [:]
        var logsWholeSince: Date?
        var logUnreadable = false
        var daemonLog: String?
        var reports: [DiagnosticReport.Reduced] = []
        var events: String?
        var consoles: [VirtualMachineID: String] = [:]
        var workerLogs: [VirtualMachineID: String] = [:]
        var guest: (VirtualMachineID, String)?
        var audit: [AuditEntry] = []
        var leftOut: [DiagnosticsLeftOut] = []

        var answered: Bool { daemon.answered }
        var namesKnown: Bool { listing != nil }
    }

    private func ask<T: Sendable>(
        by deadline: SuspendingClock.Instant? = nil, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let left = deadline.map { $0 - now() } ?? bounds.answer
        guard left > .zero else { throw outOfTime }
        do {
            return try await withDeadline(min(bounds.answer, left), on: bounds.clock, operation: body)
        } catch is DeadlineExceeded where left < bounds.answer {
            throw outOfTime
        }
    }

    private func daemon() async -> (DaemonAnswer, ServiceStatus?) {
        do {
            let status = try await ask { [service] in try await service.status() }
            return (.answered(version: status.build?.description ?? status.version), status)
        } catch ServiceError.otherBuild(let identity) {
            return (.notAnswering("it runs another build, \(identity.build)"), nil)
        } catch is DeadlineExceeded {
            return (.notAnswering("it did not answer within \(bounds.answer.spoken)"), nil)
        } catch {
            return (.notAnswering(String(describing: error)), nil)
        }
    }

    private func askDaemon(
        _ request: DiagnosticsRequest, by deadline: SuspendingClock.Instant, into gathered: inout Gathered
    ) async throws {
        (gathered.daemon, gathered.status) = await daemon()
        guard gathered.answered else { return }
        do {
            let listing = try await ask(by: deadline) { [service] in try await service.library() }
            gathered.listing = listing
            for machine in Self.libraryMachines(listing) {
                try Task.checkCancellation()
                let name = machine.status.name
                do {
                    gathered.infos[machine.id] = try await ask(by: deadline) { [service] in
                        try await service.info(of: name)
                    }
                } catch  where request.parts.contains(.machines) {
                    gathered.leftOut.append(
                        DiagnosticsLeftOut("machines/\(machine.id)/machine.json", why: String(describing: error)))
                } catch {}
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            gathered.leftOut.append(DiagnosticsLeftOut("the library", why: String(describing: error)))
        }
        do {
            gathered.jobs = try await ask(by: deadline) { [jobs] in try await jobs.jobs() }
        } catch {
            gathered.leftOut.append(DiagnosticsLeftOut("osmatesd.json's jobs", why: String(describing: error)))
        }
        do {
            gathered.trail = try await ask(by: deadline) { [audit] in try await audit.auditMachines() }
        } catch  where request.hidesPersonalDetails {
            gathered.leftOut.append(
                DiagnosticsLeftOut("hiding the names of deleted machines", why: String(describing: error)))
        } catch {}
    }

    // MARK: - Logs

    private func readLogs(
        _ request: DiagnosticsRequest, by collection: SuspendingClock.Instant, into gathered: inout Gathered
    ) async {
        let windows = DiagnosticsLog.windows(ending: request.date, length: request.window)
        let predicate = DiagnosticsLog.predicate(app: app.path)
        let own = now() + bounds.log
        let deadline = min(own, collection)
        let ranOut = collection < own ? outOfTime.description : "log show ran out of its \(bounds.log.spoken)"
        var entries: [SystemLogEntry] = []
        for (index, window) in windows.enumerated() {
            let left = deadline - now()
            do {
                guard left > .zero else { throw SystemLogProblem.timedOut }
                let found = try await log.entries(in: window, predicate: predicate, within: left)
                entries += found.filter {
                    DiagnosticsLog.keeps($0.date, in: window, isOldest: index == windows.count - 1)
                }
            } catch SystemLogProblem.notAdministrator {
                gathered.logUnreadable = true
                let instead =
                    request.parts.contains(.machines)
                    ? "osmatesd's and the running workers' own logs are in instead"
                    : "osmatesd's own log is in instead"
                gathered.leftOut.append(
                    DiagnosticsLeftOut("the unified log", why: "reading it needs an administrator account; \(instead)"))
                break
            } catch {
                let why = error as? SystemLogProblem == .timedOut ? ranOut : String(describing: error)
                // A failure past the first window keeps the newer windows' entries.
                if index == 0, error as? SystemLogProblem != .timedOut {
                    gathered.logUnreadable = true
                    gathered.leftOut.append(DiagnosticsLeftOut("the unified log", why: why))
                } else {
                    gathered.logsWholeSince = window.end
                    gathered.leftOut.append(
                        DiagnosticsLeftOut(
                            "the unified log before \(DiagnosticsJSON.timestamp(window.end))", why: why))
                }
                break
            }
        }
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            gathered.streams[entry.stream, default: []].append(entry.line)
        }
        if gathered.logUnreadable, gathered.answered {
            do {
                let start = request.start
                gathered.daemonLog = try await ask(by: collection) { [daemonLog] in
                    try await daemonLog.daemonLog(since: start, limit: Cap.smallLog)
                }
            } catch {
                gathered.leftOut.append(DiagnosticsLeftOut("logs/osmatesd.log", why: String(describing: error)))
            }
        }
    }

    // MARK: - Reports

    private func reportsStart(_ request: DiagnosticsRequest) -> Date {
        request.date.addingTimeInterval(-max(request.window, Self.reportDays).timeInterval)
    }

    // By the file's name and folder; what it holds decides whether it is OSMates'.
    static func kind(of file: DiagnosticReportFile) -> DiagnosticReport.Kind? {
        let name = file.name.split(separator: "/").last.map(String.init) ?? file.name
        if name.hasSuffix(".diag") { return .resource }
        switch file.folder {
        case .user:
            return name.hasSuffix(".ips") ? .crash : nil
        case .system:
            if name.hasPrefix("panic-"), name.hasSuffix(".panic") || name.hasSuffix(".ips") { return .panic }
            if name.hasPrefix("JetsamEvent-"), name.hasSuffix(".ips") { return .memory }
            return nil
        }
    }

    private func readReports(_ request: DiagnosticsRequest, into gathered: inout Gathered) {
        let listing = reports.list(changedSince: reportsStart(request))
        for (folder, reason) in listing.unreadable.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            gathered.leftOut.append(DiagnosticsLeftOut("the \(folder.rawValue) report folder", why: reason))
        }
        var kinds: [DiagnosticReport.Kind] = []
        if request.parts.contains(.reports) { kinds += [.crash, .resource] }
        if request.parts.contains(.panics) { kinds += [.panic, .memory] }
        for kind in kinds {
            let files = listing.files.filter { Self.kind(of: $0) == kind }
                .sorted { $0.modified != $1.modified ? $0.modified > $1.modified : $0.name < $1.name }
            var kept = 0
            for file in files where kept < kind.newest {
                let changed = DiagnosticsJSON.timestamp(file.modified)
                let named = "a \(kind.rawValue) report changed \(changed)"
                let reduction: DiagnosticReport.Reduction
                do {
                    reduction = try reduce(file, as: kind, request)
                } catch {
                    gathered.leftOut.append(DiagnosticsLeftOut(named, why: String(describing: error)))
                    continue
                }
                switch reduction {
                case .reduced(var reduced):
                    reduced.name = unique(reduced.name, among: gathered.reports.map(\.name))
                    gathered.reports.append(reduced)
                    kept += 1
                case .notOurs:
                    continue
                case .problem(let problem):
                    gathered.leftOut.append(DiagnosticsLeftOut(named, why: problem))
                }
            }
        }
    }

    // A resource report's head holds what selects it and all the archive keeps, so another program's of any size is
    // never named as left out (ADR-0100 point 5). The other kinds parse as a whole.
    private func reduce(_ file: DiagnosticReportFile, as kind: DiagnosticReport.Kind, _ request: DiagnosticsRequest)
        throws -> DiagnosticReport.Reduction
    {
        let (hides, zone) = (request.hidesPersonalDetails, request.timeZone)
        let whole = { try reports.read(file, limit: Cap.report) }
        switch kind {
        case .resource:
            let head = try reports.head(file, limit: DiagnosticReport.maximumResource)
            return DiagnosticReport.resource(
                head.text, goesOn: head.goesOn, hidesPersonalDetails: hides, timeZone: zone)
        case .crash: return DiagnosticReport.crash(try whole(), hidesPersonalDetails: hides, timeZone: zone)
        case .panic: return DiagnosticReport.panic(try whole(), timeZone: zone)
        case .memory: return DiagnosticReport.memory(try whole(), timeZone: zone)
        }
    }

    private func unique(_ name: String, among names: [String]) -> String {
        guard names.contains(name) else { return name }
        let (stem, suffix) = name.lastIndex(of: ".").map { (name[..<$0], name[$0...]) } ?? (name[...], "")
        var index = 2
        while names.contains("\(stem)-\(index)\(suffix)") {
            index += 1
        }
        return "\(stem)-\(index)\(suffix)"
    }

    // MARK: - Machines

    static func libraryMachines(_ listing: LibraryListing) -> [ListedMachine] {
        listing.machines.filter { $0.configuration != nil }.sorted {
            $0.status.name != $1.status.name ? $0.status.name < $1.status.name : $0.id.description < $1.id.description
        }
    }

    private func chosen(_ request: DiagnosticsRequest, in gathered: Gathered) -> ListedMachine? {
        guard let name = request.machine, let listing = gathered.listing else { return nil }
        return MachineReference(name).resolve(
            Self.libraryMachines(listing), id: \.id, name: \.status.name, hostName: \.status.hostName)
    }

    // Diagnostics carry no egress records (ADR-0100 point 9): a refusal keeps its reason and count, not where the
    // guest sent it.
    private static func text(of kind: VirtualMachineEvent.Kind) -> String {
        guard case .egressBlocked(let block) = kind else { return "\(kind)" }
        return "refused: \(block.reason.spoken)" + (block.count > 1 ? " (\(block.count) times)" : "")
    }

    private func readMachines(
        _ request: DiagnosticsRequest, by deadline: SuspendingClock.Instant, into gathered: inout Gathered
    ) async {
        do {
            let events = try await ask(by: deadline) { [service] in
                try await service.events(after: nil, of: nil, waiting: .zero)
            }
            gathered.events = events.map { event in
                "\(event.sequence) \(DiagnosticsJSON.timestamp(event.date)) \(event.machine) \(Self.text(of: event.kind))"
            }.joined(separator: "\n")
        } catch {
            gathered.leftOut.append(DiagnosticsLeftOut("events.log", why: String(describing: error)))
        }
        guard let listing = gathered.listing else { return }
        let chosen = chosen(request, in: gathered)?.id
        for machine in Self.libraryMachines(listing) {
            let name = machine.status.name
            let folder = "machines/\(machine.id)"
            let readsWorker = gathered.logUnreadable && machine.status.state == .running
            guard now() < deadline else {
                gathered.leftOut.append(DiagnosticsLeftOut("\(folder)/console.log", why: outOfTime.description))
                if readsWorker {
                    gathered.leftOut.append(DiagnosticsLeftOut("\(folder)/worker.log", why: outOfTime.description))
                }
                continue
            }
            let limit = machine.id == chosen ? Cap.chosenConsole : Cap.otherConsole
            do {
                gathered.consoles[machine.id] = try await ask(by: deadline) { [service] in
                    try await service.log(.console, of: name, limit: limit)
                }
            } catch {
                gathered.leftOut.append(DiagnosticsLeftOut("\(folder)/console.log", why: String(describing: error)))
            }
            guard readsWorker else { continue }
            do {
                gathered.workerLogs[machine.id] = try await ask(by: deadline) { [service] in
                    try await service.log(.worker, of: name, limit: Cap.workerLog)
                }
            } catch {
                gathered.leftOut.append(DiagnosticsLeftOut("\(folder)/worker.log", why: String(describing: error)))
            }
        }
    }

    // MARK: - The guest

    private func readGuest(
        _ request: DiagnosticsRequest, by deadline: SuspendingClock.Instant, into gathered: inout Gathered
    ) async {
        guard let machine = chosen(request, in: gathered) else {
            gathered.leftOut.append(DiagnosticsLeftOut("guest logs", why: "no machine of the library is named so"))
            return
        }
        let path = "machines/\(machine.id)/guest.log"
        guard machine.status.state == .running else {
            gathered.leftOut.append(DiagnosticsLeftOut(path, why: "\(machine.status.name) is not running"))
            return
        }
        let system = machine.configuration?.operatingSystem ?? .linux
        let (id, name, bounds) = (machine.id, machine.status.name, bounds)
        let left = deadline - now()
        do {
            let text = try await withDeadline(min(bounds.guest, left), on: bounds.clock) { [service] in
                let wait = try await withDeadline(bounds.answer, on: bounds.clock) {
                    try await service.waitForGuestAgent(of: id, upTo: bounds.agent)
                }
                guard wait.agent != nil else {
                    throw GuestLogProblem("its guest agent did not answer within \(bounds.agent.spoken)")
                }
                return try await Self.guestLog(of: system, id: id, name: name, service: service, bounds: bounds)
            }
            gathered.guest = (id, text)
        } catch is DeadlineExceeded {
            let why = left < bounds.guest ? outOfTime.description : "the guest did not answer in time"
            gathered.leftOut.append(DiagnosticsLeftOut(path, why: why))
        } catch {
            // The agent's errors are the guest's text: escaped, and cut short.
            gathered.leftOut.append(
                DiagnosticsLeftOut(path, why: GuestText.capped(GuestText.escaped(String(describing: error)))))
        }
    }

    struct GuestLogProblem: Error, CustomStringConvertible {
        var description: String

        init(_ description: String) {
            self.description = description
        }
    }

    // The agent's standard error, systemd's lines about its unit and its core dumps; never what programs it runs logged.
    public static let journal = [
        "journalctl", "--no-pager", "--quiet", "--output=short-iso-precise", "--lines=500",
        "_SYSTEMD_UNIT=osmates-agent.service", "SYSLOG_IDENTIFIER=osmates-agent", "+", "_PID=1",
        "UNIT=osmates-agent.service", "+", "COREDUMP_UNIT=osmates-agent.service",
    ]

    // Windows' System log in the guest's language: no /l, which renders nothing without en-US resources.
    public static let windowsQueries: [(about: String, query: String, count: Int)] = [
        (
            "Kernel-Power 41, BugCheck 1001, EventLog 6008 and User32 1074",
            "*[System[(EventID=41 or EventID=1001 or EventID=6008 or EventID=1074)]]", 30
        ),
        (
            "stornvme and disk errors and warnings",
            "*[System[Provider[@Name='stornvme' or @Name='disk'] and (Level=1 or Level=2 or Level=3)]]", 50
        ),
        (
            "Service Control Manager 7031 and 7034",
            "*[System[Provider[@Name='Service Control Manager'] and (EventID=7031 or EventID=7034)]]", 20
        ),
    ]

    public static func windowsArguments(query: String, count: Int) -> [String] {
        ["wevtutil.exe", "qe", "System", "/rd:true", "/f:text", "/q:\(query)", "/c:\(count)"]
    }

    private static func guestLog(
        of system: GuestOperatingSystem, id: VirtualMachineID, name: String, service: any VirtualMachineService,
        bounds: Bounds
    ) async throws -> String {
        let run = { (arguments: [String]) in
            try await withDeadline(bounds.program, on: bounds.clock) {
                try await service.run(
                    GuestCommand(arguments, timeout: bounds.program, outputLimit: GuestCommand.maximumOutputLimit),
                    in: id, machine: name)
            }
        }
        let text = { (result: GuestCommandResult) in
            String(decoding: result.standardOutput, as: UTF8.self)
                + (result.standardError.isEmpty ? "" : "\n" + String(decoding: result.standardError, as: UTF8.self))
        }
        switch system {
        case .linux:
            do {
                return text(try await run(journal))
            } catch ServiceError.guestRequestFailed(let reason) {
                return "journalctl did not start (\(GuestText.capped(reason))): OpenRC keeps no log of the agent."
            }
        case .macOS:
            let status: GuestFileStatus
            do {
                status = try await service.fileStatus(agentLog, in: id)
            } catch ServiceError.guestRequestFailed {
                return "\(agentLog) is not there: the agent has written no error."
            }
            let length = Int(min(status.size, UInt64(GuestFile.maximumChunk)))
            guard length > 0 else { return "\(agentLog) is empty: the agent has written no error." }
            let chunk = try await service.readFile(
                agentLog, offset: status.size - UInt64(length), length: length, in: id)
            return String(decoding: chunk.data, as: UTF8.self)
        case .windows:
            var sections: [String] = []
            for query in windowsQueries {
                let result = try await run(windowsArguments(query: query.query, count: query.count))
                sections.append("== \(query.about), newest \(query.count) ==\n" + text(result))
            }
            return sections.joined(separator: "\n")
        case .freeBSD:
            return GuestOperatingSystem.noGuestAgentReason
        }
    }

    // MARK: - Agent activity

    private func readAudit(
        _ request: DiagnosticsRequest, by deadline: SuspendingClock.Instant, into gathered: inout Gathered
    ) async {
        var query = AuditQuery(machine: request.machine, since: request.start)
        var bytes = 0
        do {
            repeat {
                let page = try await ask(by: deadline) { [audit, query] in try await audit.auditRecords(query) }
                for entry in page.entries {
                    bytes += entry.text.utf8.count + entry.file.utf8.count + 32
                    guard bytes <= Cap.audit else {
                        gathered.leftOut.append(
                            DiagnosticsLeftOut("audit.jsonl's later records", why: "it holds at most 4 MiB"))
                        return
                    }
                    gathered.audit.append(entry)
                }
                query.after = page.next
            } while query.after != nil
        } catch {
            let what = gathered.audit.isEmpty ? "audit.jsonl's records" : "audit.jsonl's later records"
            gathered.leftOut.append(DiagnosticsLeftOut(what, why: String(describing: error)))
        }
    }

    // MARK: - The archive

    private func terms(_ gathered: Gathered) -> RedactionTerms {
        var machines: [RedactionTerms.Machine] = []
        var guestUsers: [String] = []
        var folders: [String] = []
        var snapshots: [RedactionTerms.Snapshot] = []
        var known = Set<VirtualMachineID>()
        if let listing = gathered.listing {
            for machine in Self.libraryMachines(listing) {
                known.insert(machine.id)
                let info = gathered.infos[machine.id]
                let trailNames = gathered.trail.first { $0.id == machine.id }?.names ?? []
                let names = [machine.status.name] + [machine.status.hostName].compactMap(\.self)
                machines.append(
                    RedactionTerms.Machine(
                        names: names + trailNames.filter { !names.contains($0) },
                        hostNames: [info?.agent?.guest?.hostname].compactMap(\.self)))
                if let configuration = machine.configuration {
                    guestUsers.append(configuration.account.user)
                    folders += configuration.shares.map { $0.folder.path(percentEncoded: false) }
                    folders += [configuration.workspace?.folder].compactMap(\.self)
                }
                snapshots += (info?.snapshots ?? []).map { .init(name: $0.name, id: $0.id.uuidString) }
            }
            for creation in listing.creations where !known.contains(creation.id) {
                known.insert(creation.id)
                machines.append(
                    RedactionTerms.Machine(names: Array(Set([creation.name, creation.hostName])).sorted()))
            }
        }
        for machine in gathered.trail where !known.contains(machine.id) {
            machines.append(RedactionTerms.Machine(names: machine.names))
        }
        return RedactionTerms(
            host: host.personalTerms(), machines: machines, guestUsers: guestUsers, folders: folders,
            snapshots: snapshots)
    }

    private struct Prepared {
        var entry: DiagnosticsEntry
        var member: DiagnosticsArchive.Member
        var date: Date?
        var chosenConsole: Bool
    }

    private func compose(_ request: DiagnosticsRequest, _ gathered: Gathered) throws -> DiagnosticsOutcome {
        var redaction = Redaction(terms: terms(gathered), hidesPersonalDetails: request.hidesPersonalDetails)
        var replaced: [String: Int] = [:]
        var leftOut = gathered.leftOut
        var prepared: [Prepared] = []
        func strings(_ text: String) -> String {
            ImageMarkers.cleaned(string: redaction.apply(text), counting: &replaced)
        }
        func add(_ entry: DiagnosticsEntry, date: Date? = nil, chosenConsole: Bool = false) {
            do {
                prepared.append(
                    Prepared(
                        entry: entry, member: try DiagnosticsArchive.member(entry), date: date,
                        chosenConsole: chosenConsole))
            } catch {
                leftOut.append(DiagnosticsLeftOut(entry.path, why: String(describing: error)))
            }
        }
        func lines(_ path: String, _ part: DiagnosticsPart?, _ about: String, _ raw: String, cap: Int) {
            let (kept, cut) = DiagnosticsText.newest(raw, limit: cap)
            add(
                DiagnosticsEntry(
                    path: path, part: part, about: about, text: redaction.apply(DiagnosticsText.lines(kept)),
                    cut: cut ? "its older lines, to keep \(cap >> 10) KiB" : nil))
        }

        add(
            DiagnosticsEntry(
                path: "versions.json", part: nil, about: "OSMates', osmatesd's and the Mac's versions",
                text: try DiagnosticsJSON.document(versions(gathered), transform: strings)))
        add(
            DiagnosticsEntry(
                path: "osmatesd.json", part: nil,
                about: "osmatesd's process and shared networks; jobs and creations by their fields",
                text: try DiagnosticsJSON.document(daemonDocument(gathered), transform: strings)))
        if let events = gathered.events {
            lines("events.log", .machines, "the events osmatesd keeps, every machine's", events, cap: Cap.events)
        }
        let streams: [(SystemLogEntry.Stream, String, Int)] = [
            (.osmates, "OSMates' processes", Cap.osmatesLog),
            (.virtualization, "Apple Virtualization's errors and faults", Cap.virtualizationLog),
            (.kernel, "the kernel's lines that name OSMates", Cap.smallLog),
            (.sparkle, "the updater, Sparkle", Cap.smallLog),
        ]
        if request.parts.contains(.logs), !gathered.logUnreadable {
            for (stream, about, cap) in streams {
                lines(stream.path, .logs, about, (gathered.streams[stream] ?? []).joined(separator: "\n"), cap: cap)
            }
        }
        if let daemonLog = gathered.daemonLog {
            lines(
                "logs/osmatesd.log", .logs, "osmatesd's own entries from the window's start, or from its own if later",
                daemonLog, cap: Cap.smallLog)
        }
        let order: [DiagnosticReport.Kind] = [.crash, .resource, .panic, .memory]
        for report in gathered.reports.sorted(by: {
            ($0.kind != $1.kind)
                ? (order.firstIndex(of: $0.kind) ?? 0) < (order.firstIndex(of: $1.kind) ?? 0)
                : ($0.date != $1.date ? $0.date > $1.date : $0.name < $1.name)
        }) {
            do {
                let entry = try report.entry(strings: strings, text: { redaction.apply($0) })
                if report.kind != .resource, entry.text.utf8.count > Cap.reducedReport {
                    leftOut.append(DiagnosticsLeftOut(entry.path, why: "it is larger than 2 MiB once reduced"))
                    continue
                }
                add(entry, date: report.date)
            } catch {
                leftOut.append(DiagnosticsLeftOut(report.path, why: String(describing: error)))
            }
        }
        let chosen = chosen(request, in: gathered)?.id
        if let listing = gathered.listing {
            for machine in Self.libraryMachines(listing) {
                let folder = "machines/\(machine.id)"
                if request.parts.contains(.machines), let info = gathered.infos[machine.id] {
                    add(
                        DiagnosticsEntry(
                            path: "\(folder)/machine.json", part: .machines, about: "the machine's listed settings",
                            text: try DiagnosticsJSON.document(DiagnosticsMachine(info), transform: strings)))
                }
                if let console = gathered.consoles[machine.id] {
                    let (kept, cut) = DiagnosticsText.newest(console, limit: Cap.chosenConsole)
                    add(
                        DiagnosticsEntry(
                            path: "\(folder)/console.log", part: .machines, about: "the end of the machine's console",
                            text: redaction.apply(DiagnosticsText.lines(kept)), cut: cut ? "its older lines" : nil),
                        chosenConsole: machine.id == chosen)
                }
                if let worker = gathered.workerLogs[machine.id] {
                    lines(
                        "\(folder)/worker.log", .machines, "the running worker's own entries", worker,
                        cap: Cap.workerLog)
                }
                if let (id, guest) = gathered.guest, id == machine.id {
                    lines(
                        "\(folder)/guest.log", .guest, "the guest agent's log and the guest's system events", guest,
                        cap: Cap.guestLog)
                }
            }
        }
        if request.parts.contains(.audit), gathered.answered {
            let text = try gathered.audit.map { entry in
                try DiagnosticsJSON.document(
                    object: ["file": entry.file, "line": entry.line, "text": entry.text] as [String: Any],
                    transform: { redaction.apply($0) }, pretty: false)
            }.joined(separator: "\n")
            add(
                DiagnosticsEntry(
                    path: "audit.jsonl", part: .audit,
                    about: "the audit trail's records of the window, each with its file and line", text: text))
        }

        prepared = fit(prepared, under: request.folderName, leftOut: &leftOut)

        let entries = prepared.map {
            DiagnosticsManifest.Entry(
                path: $0.entry.path, part: $0.entry.part, bytes: $0.member.size, about: $0.entry.about,
                cut: $0.entry.cut)
        }
        let memberReplaced = prepared.reduce(into: [String: Int]()) {
            $0.merge($1.member.replaced, uniquingKeysWith: +)
        }
        let manifest = DiagnosticsManifest(
            created: request.date, osmates: app.version, request: request, osmatesd: gathered.daemon.description,
            logsWholeSince: gathered.logsWholeSince, entries: entries, leftOut: leftOut,
            replaced: replaced.merging(memberReplaced, uniquingKeysWith: +),
            redacted: Dictionary(uniqueKeysWithValues: redaction.counts.map { ($0.key.rawValue, $0.value) }),
            namesKnown: gathered.namesKnown)
        let manifestText = try DiagnosticsJSON.document(manifest, transform: strings)
        var archive = DiagnosticsArchive(folder: request.folderName, date: request.date, timeZone: request.timeZone)
        try archive.add(
            DiagnosticsEntry(path: "manifest.json", part: nil, about: "what each entry holds", text: manifestText))
        for item in prepared {
            try archive.add(item.member)
        }
        let data = archive.data()
        return DiagnosticsOutcome(
            archive: data,
            result: DiagnosticsResult(
                fileName: request.fileName, bytes: data.count, entries: archive.paths, leftOut: leftOut,
                osmatesd: gathered.daemon.description))
    }

    // Over 20 MiB deflated or 64 MiB whole: osmates.log loses its older half once, then reports go oldest first, then
    // the consoles of machines that were not chosen, then the largest entries left (ADR-0100 point 12).
    private func fit(_ prepared: [Prepared], under folder: String, leftOut: inout [DiagnosticsLeftOut]) -> [Prepared] {
        var items = prepared
        let room = min(Cap.manifestRoom, bounds.deflated / 8)
        let deflated = { (items: [Prepared]) in
            items.reduce(DiagnosticsArchive.endRecordSize) { $0 + $1.member.archivedSize(under: folder) }
        }
        let unpacked = { (items: [Prepared]) in items.reduce(0) { $0 + $1.member.size } }
        let passes = { (items: [Prepared]) -> String? in
            if deflated(items) > bounds.deflated - room {
                return "the archive keeps within \(Self.bytes(bounds.deflated))"
            }
            if unpacked(items) > bounds.size - room {
                return "the archive keeps within \(Self.bytes(bounds.size)) unpacked"
            }
            return nil
        }
        if let why = passes(items),
            let index = items.firstIndex(where: { $0.entry.path == SystemLogEntry.Stream.osmates.path })
        {
            var entry = items[index].entry
            entry.text = DiagnosticsText.newest(entry.text, limit: entry.text.utf8.count / 2).text
            entry.cut = "its older half, as \(why)"
            if let member = try? DiagnosticsArchive.member(entry) {
                items[index] = Prepared(entry: entry, member: member, date: nil, chosenConsole: false)
            }
        }
        let reports = items.filter { $0.entry.path.hasPrefix("reports/") }
            .sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        let consoles = items.filter { $0.entry.path.hasSuffix("/console.log") && !$0.chosenConsole }
        for item in reports + consoles {
            guard let why = passes(items) else { break }
            items.removeAll { $0.entry.path == item.entry.path }
            leftOut.append(DiagnosticsLeftOut(item.entry.path, why: why))
        }
        let essential: Set<String> = ["versions.json", "osmatesd.json"]
        while let why = passes(items),
            let largest = items.filter({ !essential.contains($0.entry.path) }).max(by: {
                $0.member.archivedSize(under: folder) < $1.member.archivedSize(under: folder)
            })
        {
            items.removeAll { $0.entry.path == largest.entry.path }
            leftOut.append(DiagnosticsLeftOut(largest.entry.path, why: why))
        }
        return items
    }

    // 20 MiB, or 160 KiB for a bound that is no whole MiB.
    static func bytes(_ count: Int) -> String {
        count % (1 << 20) == 0 ? "\(count >> 20) MiB" : "\(count >> 10) KiB"
    }

    private struct Versions: Encodable {
        struct OSMates: Encodable {
            var version: String?
            var build: String?
            var engine: String?
            var channel: String?
            var path: String
            var agents: [GuestAgentManifest.Entry]
        }

        struct Daemon: Encodable {
            var version: String
            var build: String?
            var processIdentifier: Int32
            var startedAt: Date
            var host: HostCapacity
        }

        var osmates: OSMates
        var osmatesd: Daemon?
        var mac: HostDescription
    }

    private func versions(_ gathered: Gathered) -> Versions {
        Versions(
            osmates: Versions.OSMates(
                version: app.build?.version, build: app.build?.signature, engine: app.build?.engine,
                channel: app.channel, path: app.path, agents: app.agents),
            osmatesd: gathered.status.map {
                Versions.Daemon(
                    version: $0.version, build: $0.build?.signature, processIdentifier: $0.processIdentifier,
                    startedAt: $0.startedAt, host: $0.host)
            }, mac: host.facts())
    }

    private struct DaemonDocument: Encodable {
        struct Network: Encodable {
            var name: String
            var mode: String
            var subnet: String?
        }

        struct Job: Encodable {
            var id: String
            var machine: String
            var createdAt: Date
            var updatedAt: Date
            var end: AuditDetail.Detail
        }

        struct Creation: Encodable {
            var id: String
            var name: String
            var template: String
            var state: String
            var step: String?
        }

        var answer: String
        var processIdentifier: Int32?
        var startedAt: Date?
        var version: String?
        var build: String?
        var runningNetworks: [Network]
        var jobs: [Job]
        var creations: [Creation]
    }

    // Jobs by their structured fields, never their summary or progress, which can hold a command line (ADR-0100
    // point 9).
    private func daemonDocument(_ gathered: Gathered) -> DaemonDocument {
        DaemonDocument(
            answer: gathered.daemon.description, processIdentifier: gathered.status?.processIdentifier,
            startedAt: gathered.status?.startedAt, version: gathered.status?.version,
            build: gathered.status?.build?.signature,
            runningNetworks: (gathered.status?.runningNetworks ?? []).map {
                DaemonDocument.Network(name: $0.name, mode: $0.mode.rawValue, subnet: $0.subnet?.description)
            },
            jobs: gathered.jobs.sorted { $0.createdAt < $1.createdAt }.map {
                DaemonDocument.Job(
                    id: $0.id.description, machine: $0.machine, createdAt: $0.createdAt, updatedAt: $0.updatedAt,
                    end: AuditDetail.jobEnd($0))
            },
            creations: (gathered.listing?.creations ?? []).map { creation in
                switch creation.state {
                case .inProgress(let step, _):
                    DaemonDocument.Creation(
                        id: creation.id.description, name: creation.name, template: creation.creation.request.image,
                        state: "in progress", step: step.description)
                case .interrupted:
                    DaemonDocument.Creation(
                        id: creation.id.description, name: creation.name, template: creation.creation.request.image,
                        state: "interrupted", step: nil)
                }
            })
    }
}
