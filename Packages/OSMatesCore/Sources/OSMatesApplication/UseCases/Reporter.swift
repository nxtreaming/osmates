import Foundation
import OSMatesDomain

// The app's reports to osmates.com (ADR-0126). With both switches off a round reads no report folder, asks osmatesd
// nothing, writes nothing and makes no request. Otherwise it makes the summaries of what happened since the switch
// went on, then, only when something waits, asks the endpoint what it takes and posts that, oldest first.
public actor Reporter {
    public struct Status: Hashable, Sendable {
        public var lastSent: Date?
        public var waiting: ReportWaiting?

        public init(lastSent: Date? = nil, waiting: ReportWaiting? = nil) {
            self.lastSent = lastSent
            self.waiting = waiting
        }
    }

    public struct Listing: Hashable, Sendable {
        public var waiting: [OutboxReport]
        public var sent: [OutboxReport]

        public init(waiting: [OutboxReport] = [], sent: [OutboxReport] = []) {
            self.waiting = waiting
            self.sent = sent
        }
    }

    private let switches: any ReportSwitches
    private let outbox: any ReportOutbox
    private let transport: any ReportTransport
    private let reports: any DiagnosticReports
    private let host: any HostFacts
    private let library: @Sendable () async throws -> LibraryListing
    private let audit: any AuditService
    private let hangs: any HangReports
    private let app: ReportApp
    private let firstRound: Duration
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var last: Task<Void, Never>?
    private var hangReading: Task<Void, Never>?

    // `library` is osmatesd's listing, which the app asks through its service.
    public init(
        switches: any ReportSwitches, outbox: any ReportOutbox, transport: any ReportTransport,
        reports: any DiagnosticReports, host: any HostFacts,
        library: @escaping @Sendable () async throws -> LibraryListing, audit: any AuditService,
        hangs: any HangReports, app: ReportApp, firstRound: Duration = ReportLimits.firstRound,
        clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = { .now },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.switches = switches
        self.outbox = outbox
        self.transport = transport
        self.reports = reports
        self.host = host
        self.library = library
        self.audit = audit
        self.hangs = hangs
        self.app = app
        self.firstRound = firstRound
        self.clock = clock
        self.now = now
        self.log = log
    }

    // For the app's life: what a switch turned off left is deleted, hangs are read while the crash switch is on, and a
    // round runs after the first delay, then every 24 hours.
    public func run() async {
        turnOffWhenManaged()
        for which in ReportSwitch.allCases where switches.since(which) == nil {
            clear(which)
        }
        followHangs()
        do {
            try await clock.sleep(for: firstRound)
            while !Task.isCancelled {
                await round()
                try await clock.sleep(for: ReportLimits.roundEvery)
            }
        } catch {
            stopHangs()
        }
    }

    // One round at a time: a round asked for while one runs follows it.
    public func round() async {
        let previous = last
        let next = Task {
            await previous?.value
            await self.makeAndSend()
        }
        last = next
        await next.value
    }

    // Turning a switch off deletes what of its kinds waits; the crash switch also starts or stops reading hangs.
    public func switchChanged(_ which: ReportSwitch) {
        if switches.since(which) == nil {
            clear(which)
        }
        if which == .crashReports {
            followHangs()
        }
    }

    public func status() -> Status {
        guard let state = try? outbox.state() else { return Status() }
        let waits = !((try? outbox.pending()) ?? []).isEmpty
        return Status(lastSent: state.lastSent, waiting: waits ? state.waiting : nil)
    }

    // An outbox that can't be read, a folder or one of its reports, throws, so Show Reports says so instead of showing
    // none.
    public func listing() throws -> Listing {
        Listing(
            waiting: try outbox.pending().sorted { $0.date > $1.date },
            sent: try outbox.sent().sorted { $0.date > $1.date })
    }

    // A profile that forces AllowsReports to false turns both switches off for good: once it goes, they stay off until
    // the person turns one on, and nothing of its time is reported.
    private func turnOffWhenManaged() {
        guard !switches.isAllowed else { return }
        for which in ReportSwitch.allCases {
            switches.set(which, on: false, at: now())
        }
    }

    private func clear(_ which: ReportSwitch) {
        for kind in which.kinds {
            do {
                try outbox.clear(kind: kind)
            } catch {
                log("The waiting \(kind.rawValue) reports could not be deleted: \(error)")
            }
        }
    }

    private func makeAndSend() async {
        turnOffWhenManaged()
        for which in ReportSwitch.allCases where switches.since(which) == nil {
            clear(which)
        }
        let crashSince = switches.since(.crashReports)
        let usageSince = switches.since(.usageStatistics)
        if crashSince == nil {
            stopHangs()
        }
        guard crashSince != nil || usageSince != nil else { return }
        let start = now()
        var state = (try? outbox.state()) ?? ReporterState()
        await make(crashSince: crashSince, usageSince: usageSince, state: &state, at: start)
        trim()
        // Saved before posting too, so a quit while posting doesn't make the same days again.
        save(state)
        await send(&state, at: start)
        save(state)
    }

    private func save(_ state: ReporterState) {
        do {
            try outbox.setState(state)
        } catch {
            log("The reports' state could not be saved: \(error)")
        }
    }

    private func isOn(_ report: OutboxReport) -> Bool {
        switches.since(ReportSwitch(report.kind)) != nil
    }

    // MARK: - Making

    private func make(crashSince: Date?, usageSince: Date?, state: inout ReporterState, at start: Date) async {
        let days = usageSince.map { UsageDay.days(since: $0, made: state.lastUsageDay, now: start) } ?? []
        let crashFrom = crashSince.map { max($0, state.lastScan ?? $0) }
        let from = [crashFrom, days.first.flatMap(ReportDay.interval)?.start].compactMap(\.self).min()
        let summaries = from.map(crashSummaries(changedSince:)) ?? []
        if let crashSince, let crashFrom {
            for (summary, mac, date, modified) in summaries
            where modified >= crashFrom && date > crashSince && state.incidents[summary.incident] == nil {
                add(ReportEnvelope(app: app, mac: mac, crash: summary), made: start)
                state.incidents[summary.incident] = start
            }
            state.lastScan = start
        }
        state.incidents = state.incidents.filter { start.timeIntervalSince($0.value) < ReportLimits.incidentAge }
        if let usageSince, !days.isEmpty {
            await makeUsage(days, since: usageSince, crashes: summaries.map(\.summary), state: &state, at: start)
        }
    }

    // The person's crash reports changed since `date`, each read whole up to 4 MiB, made into summaries; the system's
    // folder holds no OSMates process's.
    private func crashSummaries(changedSince date: Date) -> [(
        summary: CrashSummary, mac: ReportMac, date: Date, modified: Date
    )] {
        let listing = reports.list(changedSince: date)
        if let reason = listing.unreadable[.user] {
            log("The crash reports could not be listed: \(reason)")
        }
        return listing.files.compactMap { file in
            guard file.folder == .user, file.name.hasSuffix(".ips") else { return nil }
            let text: String
            do {
                text = try reports.read(file, limit: ReportLimits.reportBytes)
            } catch {
                log("A crash report was left out: \(error)")
                return nil
            }
            switch CrashSummary.make(ips: text, appVersion: app.version) {
            case .summary(let summary, let mac, let date): return (summary, mac, date, file.modified)
            case .problem(let reason):
                log("A crash report was left out: \(reason)")
                return nil
            case .notOurs, .otherVersion: return nil
            }
        }
    }

    // Without osmatesd's answer the days wait for the next round. A switch turned off or on again while osmatesd
    // answers ends the making.
    private func makeUsage(
        _ days: [String], since: Date, crashes: [CrashSummary], state: inout ReporterState, at start: Date
    ) async {
        let facts = host.facts()
        let listing: LibraryListing
        let audited: [AuditedMachine]
        do {
            listing = try await library()
            audited = try await audit.auditMachines()
        } catch {
            log("Usage statistics wait for osmatesd: \(error)")
            return
        }
        for day in days {
            guard let interval = ReportDay.interval(day) else { continue }
            let records: [AuditRecord]
            do {
                records = try await self.records(in: interval)
            } catch {
                log("Usage statistics wait for osmatesd's trail: \(error)")
                return
            }
            guard switches.since(.usageStatistics) == since else { return }
            let usage = UsageDay.make(
                day: day, host: facts, listing: listing,
                clonedFrom: Dictionary(audited.compactMap { machine in machine.origin.map { (machine.id, $0) } }) {
                    first, _ in first
                }, records: records, crashes: UsageDay.crashes(crashes, on: day))
            add(ReportEnvelope(app: app, mac: ReportMac(facts), usage: usage), made: start)
            state.lastUsageDay = day
        }
    }

    // Forward pages of the day, one record past the cap at most.
    private func records(in interval: DateInterval) async throws -> [AuditRecord] {
        var records: [AuditRecord] = []
        var after: AuditCursor?
        repeat {
            let page = try await audit.auditRecords(
                AuditQuery(since: interval.start, until: interval.end, after: after))
            for entry in page.entries {
                if case .success(let parsed) = AuditLine.parse(Data(entry.text.utf8)) {
                    records.append(parsed.record)
                }
            }
            after = page.next
        } while after != nil && records.count <= ReportLimits.trailRecords
        return records
    }

    private func add(_ envelope: ReportEnvelope, made: Date) {
        do {
            try envelope.check()
            try outbox.add(OutboxReport(id: envelope.id, kind: envelope.kind, date: made, data: envelope.encoded()))
        } catch {
            log("A \(envelope.kind.rawValue) report was not kept: \(error)")
        }
    }

    // The oldest go first past each kind's cap.
    private func trim() {
        guard let pending = try? outbox.pending() else { return }
        for kind in ReportKind.allCases {
            let reports = pending.filter { $0.kind == kind }.sorted { $0.date < $1.date }
            for report in reports.dropLast(ReportLimits.outbox[kind] ?? 0) {
                try? outbox.remove(id: report.id)
            }
        }
    }

    // MARK: - Sending

    private func send(_ state: inout ReporterState, at start: Date) async {
        let pending = ((try? outbox.pending()) ?? []).filter(isOn).sorted { $0.date < $1.date }
        guard !pending.isEmpty else { return }
        if let retryAfter = state.retryAfter, retryAfter > start { return }
        state.retryAfter = nil
        let accepted: Set<ReportKind>
        let maxBytes: Int
        switch await transport.endpoint() {
        case .accepts(let kinds, let bytes):
            accepted = kinds
            maxBytes = bytes
        case .missing:
            state.waiting = .notTaken
            return
        case .wait(let after):
            wait(after, &state, at: start)
            return
        case .unreachable(let reason):
            log("osmates.com could not be reached: \(reason)")
            state.waiting = .unreachable
            return
        }
        state.waiting = pending.contains { !accepted.contains($0.kind) } ? .notTaken : nil
        var posts = 0
        for report in pending where accepted.contains(report.kind) {
            guard posts < ReportLimits.postsPerRound else { break }
            guard let envelope = try? ReportEnvelope.decode(report.data), envelope.id == report.id,
                envelope.kind == report.kind, report.data.count <= maxBytes
            else {
                log("A waiting \(report.kind.rawValue) report failed its check and was deleted")
                try? outbox.remove(id: report.id)
                continue
            }
            if posts > 0 {
                do {
                    try await clock.sleep(for: ReportLimits.betweenPosts)
                } catch {
                    return
                }
            }
            // Turning its switch off while the round waited deleted it.
            guard isOn(report), (try? outbox.contains(id: report.id)) == true else { continue }
            posts += 1
            switch await transport.send(report.data) {
            case .stored, .duplicate:
                let sent = now()
                do {
                    try outbox.markSent(report.id, at: sent)
                } catch {
                    log("A sent report could not be moved: \(error)")
                }
                state.lastSent = sent
            case .refused(let status):
                log("osmates.com refused a \(report.kind.rawValue) report with \(status); it was deleted")
                try? outbox.remove(id: report.id)
            case .wait(let after):
                wait(after, &state, at: start)
                return
            case .unavailable(let reason):
                log("osmates.com took no report: \(reason)")
                state.waiting = .unreachable
                return
            }
        }
    }

    private func wait(_ after: Duration?, _ state: inout ReporterState, at start: Date) {
        let seconds = after.map { Double($0.components.seconds) } ?? ReportLimits.longestWait
        state.retryAfter = start.addingTimeInterval(min(max(seconds, 0), ReportLimits.longestWait))
        state.waiting = .notTaken
    }

    // MARK: - Hangs

    private func followHangs() {
        guard switches.since(.crashReports) != nil else {
            stopHangs()
            return
        }
        guard hangReading == nil else { return }
        let readings = hangs.start()
        hangReading = Task { [weak self] in
            for await reading in readings {
                await self?.take(reading)
            }
        }
    }

    private func stopHangs() {
        guard let hangReading else { return }
        hangReading.cancel()
        self.hangReading = nil
        hangs.stop()
    }

    private func take(_ reading: HangReading) {
        guard let since = switches.since(.crashReports),
            let summary = HangSummary.make(reading, appVersion: app.version, since: since)
        else { return }
        add(ReportEnvelope(app: app, mac: ReportMac(host.facts()), hang: summary), made: now())
        trim()
    }
}
