import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// The app's rounds of reports over fakes of the switches, the outbox, osmates.com, the report folders, osmatesd and
// MetricKit (ADR-0126).
@Suite(.timeLimit(.minutes(1))) struct ReporterTests {
    static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "OSMatesDomainTests/Fixtures")
    // 2026-10-27 15:15:01 UTC, the planted worker's crash.
    static let crashed = Date(timeIntervalSince1970: 1_793_114_101)
    static let since = crashed.addingTimeInterval(-3600)
    static let later = crashed.addingTimeInterval(86400)
    // Usage on since now, so a round makes no usage day of its own.
    static let both: [ReportSwitch: Date] = [.crashReports: since, .usageStatistics: later]

    static func planted(
        incident: String = "5EED0000-1234-4567-89AB-CDEF01234567", at date: Date = ReporterTests.crashed
    ) throws
        -> String
    {
        let text = try String(contentsOf: fixtures.appending(path: "Reports/planted.ips"), encoding: .utf8)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 7 * 3600)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SS Z"
        return text.replacingOccurrences(
            of: "\"timestamp\":\"2026-10-27 22:15:01.00 +0700\"",
            with: "\"timestamp\":\"\(formatter.string(from: date))\""
        ).replacingOccurrences(of: "5EED0000-1234-4567-89AB-CDEF01234567", with: incident)
    }

    static func line(_ record: AuditRecord) throws -> AuditEntry {
        let line = try AuditLine.encode(record).line.dropLast()
        return AuditEntry(
            file: "000000000001-2026-10-27T00-00-00Z.jsonl", line: Int(record.seq),
            text: String(decoding: line, as: UTF8.self))
    }

    struct World {
        let switches: FakeReportSwitches
        let outbox = FakeReportOutbox()
        let transport: FakeReportTransport
        let reports = FakeDiagnosticReports()
        // The library's listing, or the error osmatesd's absence gives; each call is counted.
        let listing = Locked<Result<LibraryListing, POSIXError>>(.success(LibraryListing()))
        let listings = Locked(0)
        // Runs while osmatesd answers the listing, as a person's click can.
        let whileListing = Locked<(@Sendable () -> Void)?>(nil)
        let audit: FakeAuditService
        let hangs = FakeHangReports()
        let clock = ManualClock()
        let now: Locked<Date>
        let logged = Locked<[String]>([])
        let reporter: Reporter

        init(
            on: [ReportSwitch: Date] = [.crashReports: ReporterTests.since], allowed: Bool = true,
            transport: FakeReportTransport = FakeReportTransport(), entries: [AuditEntry] = [],
            machines: [AuditedMachine] = [], pageSize: Int = 1000, now: Date = ReporterTests.later
        ) {
            switches = FakeReportSwitches(on: on, allowed: allowed)
            self.transport = transport
            audit = FakeAuditService(entries: entries, machines: machines, pageSize: pageSize)
            let now = Locked(now)
            self.now = now
            let logged = logged
            let (listing, listings, whileListing) = (listing, listings, whileListing)
            reporter = Reporter(
                switches: switches, outbox: outbox, transport: transport, reports: reports, host: FakeHostFacts(),
                library: {
                    listings.withLock { $0 += 1 }
                    whileListing.value?()
                    return try listing.value.get()
                }, audit: audit, hangs: hangs, app: ReportApp(version: "0.1.0", channel: .beta),
                firstRound: .seconds(60), clock: clock, now: { now.value },
                log: { line in logged.withLock { $0.append(line) } })
        }

        func crash(_ name: String, _ text: String, modified: Date = ReporterTests.crashed) {
            reports.add(name, in: .user, modified: modified, text: text)
        }

        // A round, the clock moved past each pause between posts.
        func round() async throws {
            try await finish(Task { await reporter.round() })
        }

        func finish(_ task: Task<Void, Never>) async throws {
            let clock = clock
            let moving = Task {
                while true {
                    if clock.sleepers > 0 {
                        clock.advance(by: .seconds(1))
                    }
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
            defer { moving.cancel() }
            try await value(of: task)
        }

        func envelopes() throws -> [ReportEnvelope] {
            try outbox.pending().map { try ReportEnvelope.decode($0.data) }
        }

        func report(_ kind: ReportKind, made: Date, id: UUID = UUID()) throws -> OutboxReport {
            let usage = UsageDay(
                day: "2026-10-26", memoryGiB: 24, systems: [], crashes: UsageDay.Crashes(), truncated: false)
            let mac = ReportMac(model: "Mac16,11", macOS: "27.0.1", macOSBuild: "26A434")
            let app = ReportApp(version: "0.1.0", channel: .beta)
            let envelope: ReportEnvelope
            switch kind {
            case .usage: envelope = ReportEnvelope(id: id, app: app, mac: mac, usage: usage)
            case .crash:
                let ips = try ReporterTests.planted(incident: id.uuidString)
                guard case .summary(let summary, let reported, _) = CrashSummary.make(ips: ips, appVersion: "0.1.0")
                else { throw CancellationError() }
                envelope = ReportEnvelope(id: id, app: app, mac: reported, crash: summary)
            case .hang:
                envelope = ReportEnvelope(
                    id: id, app: app, mac: mac,
                    hang: HangSummary(
                        day: "2026-10-26", process: .app, version: "0.1.0", milliseconds: 4200, threads: [],
                        binaries: []))
            }
            return OutboxReport(id: id, kind: kind, date: made, data: try envelope.encoded())
        }
    }

    @Test func offByDefaultReadsNothingAndSendsNothing() async throws {
        let world = World(on: [:])
        world.crash("OSMatesWorker-2026-10-27-221501.ips", try Self.planted())
        await world.reporter.round()
        await world.reporter.switchChanged(.crashReports)
        #expect(world.reports.reads.isEmpty && world.reports.lists == 0)
        #expect(world.audit.queries.isEmpty && world.listings.value == 0)
        #expect(world.transport.requests == 0)
        #expect(world.outbox.writes == 0 && world.outbox.savedState == nil)
        #expect(world.hangs.starts == 0)
    }

    @Test func takesOnlyCrashesAfterTheSwitch() async throws {
        let world = World()
        world.crash(
            "before.ips",
            try Self.planted(incident: "11111111-0000-4000-8000-000000000001", at: Self.since.addingTimeInterval(-60)))
        world.crash("after.ips", try Self.planted())
        world.transport.discovery = .missing
        try await world.round()
        let envelopes = try world.envelopes()
        #expect(envelopes.map(\.crash?.incident) == ["5EED0000-1234-4567-89AB-CDEF01234567"])
        #expect(envelopes.first?.app == ReportApp(version: "0.1.0", channel: .beta))
    }

    @Test func sendsEachIncidentOnce() async throws {
        let world = World()
        world.crash("after.ips", try Self.planted())
        try await world.round()
        #expect(world.transport.bodies.count == 1)
        world.now.withLock { $0 = $0.addingTimeInterval(86400) }
        world.crash("Retired/after.ips", try Self.planted(), modified: Self.later.addingTimeInterval(3600))
        try await world.round()
        #expect(world.transport.bodies.count == 1 && world.transport.discoveries == 1)
        #expect(try world.outbox.sent().count == 1 && world.outbox.savedState?.lastSent == Self.later)
    }

    @Test func readsCrashBodiesWhenOnlyUsageIsOn() async throws {
        let world = World(on: [.usageStatistics: Self.since.addingTimeInterval(-86400)])
        world.crash("after.ips", try Self.planted())
        world.transport.discovery = .missing
        try await world.round()
        let envelopes = try world.envelopes()
        #expect(envelopes.allSatisfy { $0.kind == .usage })
        let day = try #require(envelopes.first { $0.usage?.day == "2026-10-27" }?.usage)
        #expect(day.crashes.worker == 1)
        #expect(world.reports.reads == ["user/after.ips"])
    }

    @Test func skipsTheDayWithoutOsmatesd() async throws {
        let world = World(on: [.usageStatistics: Self.since.addingTimeInterval(-86400)])
        world.transport.discovery = .missing
        world.listing.withLock { $0 = .failure(POSIXError(.ECONNREFUSED)) }
        try await world.round()
        #expect(try world.envelopes().isEmpty)
        #expect(world.outbox.savedState?.lastUsageDay == nil)
        world.listing.withLock { $0 = .success(LibraryListing()) }
        try await world.round()
        #expect(try world.envelopes().map(\.usage?.day) == ["2026-10-27"])
        #expect(world.outbox.savedState?.lastUsageDay == "2026-10-27")
    }

    @Test func countsADaysStartsFromTheTrail() async throws {
        let id = VirtualMachineID()
        let entries = try [VirtualMachineState.starting, .running].enumerated().map { index, state in
            try Self.line(
                AuditRecord(
                    seq: UInt64(index + 1), time: AuditRecord.time(Self.crashed.addingTimeInterval(Double(index))),
                    type: .event, machine: AuditMachine(id: id, name: "acme-build-box"), op: "state",
                    detail: ["state": AuditValue(state.rawValue)], prev: ""))
        }
        let world = World(
            on: [.usageStatistics: Self.since.addingTimeInterval(-86400)], entries: entries,
            machines: [AuditedMachine(id: id, names: ["acme-build-box"], origin: nil)])
        world.transport.discovery = .missing
        try await world.round()
        let usage = try #require(try world.envelopes().first?.usage)
        #expect(
            usage.systems == [UsageDay.Machines(system: .unknown, image: nil, machines: 0, starts: 1, failedStarts: 0)])
        #expect(world.audit.queries.first?.since == ReportDay.interval("2026-10-27")?.start)
    }

    @Test func offDeletesPendingOfThatKind() async throws {
        let world = World(on: [.crashReports: Self.since, .usageStatistics: Self.since])
        try world.outbox.add(try world.report(.crash, made: Self.later))
        try world.outbox.add(try world.report(.hang, made: Self.later))
        try world.outbox.add(try world.report(.usage, made: Self.later))
        world.switches.set(.crashReports, on: false, at: Self.later)
        await world.reporter.switchChanged(.crashReports)
        #expect(try world.outbox.pending().map(\.kind) == [.usage])
        world.switches.set(.usageStatistics, on: false, at: Self.later)
        await world.reporter.switchChanged(.usageStatistics)
        #expect(try world.outbox.pending().isEmpty)
    }

    @Test func managedOffActsAsOff() async throws {
        let world = World(on: Self.both, allowed: false)
        world.crash("after.ips", try Self.planted())
        try world.outbox.add(try world.report(.crash, made: Self.later))
        let run = Task { await world.reporter.run() }
        try await eventually(every: .milliseconds(1)) { try world.outbox.pending().isEmpty }
        run.cancel()
        await run.value
        #expect(world.hangs.starts == 0)
        try await world.round()
        #expect(world.reports.reads.isEmpty && world.reports.lists == 0)
        #expect(world.transport.requests == 0 && world.audit.queries.isEmpty)
        // The profile goes: the switches stay off and nothing of its time is read.
        world.switches.isAllowed = true
        #expect(ReportSwitch.allCases.allSatisfy { world.switches.since($0) == nil })
        try await world.round()
        #expect(world.reports.lists == 0 && world.transport.requests == 0)
    }

    @Test func aRoundUnderAProfileTurnsBothOffForGood() async throws {
        let world = World(on: Self.both, allowed: false)
        try await world.round()
        world.switches.isAllowed = true
        #expect(ReportSwitch.allCases.allSatisfy { world.switches.since($0) == nil })
    }

    @Test func turningCrashReportsOffInARoundPostsNoMore() async throws {
        let world = World()
        for index in 0..<3 {
            try world.outbox.add(try world.report(.hang, made: Self.since.addingTimeInterval(Double(index))))
        }
        let round = Task { await world.reporter.round() }
        let paused = try await Waiting.until(on: ContinuousClock(), timeout: .seconds(10), every: .milliseconds(1)) {
            world.clock.sleepers == 1
        }
        #expect(paused && world.transport.bodies.count == 1)
        world.switches.set(.crashReports, on: false, at: Self.later)
        await world.reporter.switchChanged(.crashReports)
        try await world.finish(round)
        #expect(try world.transport.bodies.count == 1 && world.outbox.pending().isEmpty)
    }

    @Test func turningUsageOffWhileOsmatesdAnswersMakesNoDay() async throws {
        let world = World(on: [.usageStatistics: Self.since.addingTimeInterval(-86400)])
        let switches = world.switches
        world.whileListing.withLock {
            $0 = { switches.set(.usageStatistics, on: false, at: ReporterTests.later) }
        }
        try await world.round()
        #expect(world.listings.value == 1)
        #expect(try world.envelopes().isEmpty && world.transport.requests == 0)
        #expect(world.outbox.savedState?.lastUsageDay == nil)
    }

    @Test func postsNothingOfASwitchThatIsOff() async throws {
        let world = World()
        try world.outbox.add(try world.report(.usage, made: Self.since))
        try world.outbox.add(try world.report(.hang, made: Self.since.addingTimeInterval(1)))
        try await world.round()
        #expect(try world.transport.bodies.map { try ReportEnvelope.decode($0).kind } == [.hang])
        #expect(try world.outbox.pending().isEmpty && world.outbox.sent().map(\.kind) == [.hang])
    }

    @Test func savesTheStateBeforePosting() async throws {
        let world = World(on: [.usageStatistics: Self.since.addingTimeInterval(-86400)])
        try world.outbox.add(try world.report(.usage, made: Self.since))
        let round = Task { await world.reporter.round() }
        let paused = try await Waiting.until(on: ContinuousClock(), timeout: .seconds(10), every: .milliseconds(1)) {
            world.clock.sleepers == 1
        }
        #expect(paused && world.transport.bodies.count == 1)
        #expect(world.outbox.savedState?.lastUsageDay == "2026-10-27" && world.outbox.savedState?.lastSent == nil)
        try await world.finish(round)
        #expect(world.transport.bodies.count == 2 && world.outbox.savedState?.lastSent == Self.later)
    }

    @Test func readsEveryPageOfTheDay() async throws {
        let id = VirtualMachineID()
        let entries = try (0..<6).map { index in
            try Self.line(
                AuditRecord(
                    seq: UInt64(index + 1), time: AuditRecord.time(Self.crashed.addingTimeInterval(Double(index))),
                    type: .event, machine: AuditMachine(id: id, name: "acme-build-box"), op: "state",
                    detail: [
                        "state": AuditValue(
                            (index.isMultiple(of: 2) ? VirtualMachineState.starting : .running).rawValue)
                    ], prev: ""))
        }
        let world = World(
            on: [.usageStatistics: Self.since.addingTimeInterval(-86400)], entries: entries,
            machines: [AuditedMachine(id: id, names: ["acme-build-box"], origin: nil)], pageSize: 2)
        world.transport.discovery = .missing
        try await world.round()
        let usage = try #require(try world.envelopes().first?.usage)
        #expect(usage.systems.first?.starts == 3 && !usage.truncated)
        #expect(world.audit.queries.count == 3)
        #expect(
            world.audit.queries.first?.after == nil && world.audit.queries.dropFirst().allSatisfy { $0.after != nil })
    }

    @Test func makesNoRequestWhileNothingWaits() async throws {
        let world = World()
        try await world.round()
        #expect(world.transport.requests == 0)
        #expect(world.outbox.savedState?.lastScan == Self.later)
    }

    @Test(arguments: [ReportDiscovery.missing, .unreachable("The Internet connection appears to be offline.")])
    func keepsAllWhenTheEndpointIsMissing(_ discovery: ReportDiscovery) async throws {
        let world = World(transport: FakeReportTransport(discovery: discovery))
        world.crash("after.ips", try Self.planted())
        try await world.round()
        #expect(world.transport.bodies.isEmpty && world.transport.discoveries == 1)
        #expect(try world.outbox.pending().count == 1)
        let status = await world.reporter.status()
        #expect(status.waiting == (discovery == .missing ? .notTaken : .unreachable) && status.lastSent == nil)
        world.transport.discovery = .accepts([.crash], maxBytes: ReportLimits.maximumBytes)
        try await world.round()
        #expect(try world.transport.bodies.count == 1 && world.outbox.pending().isEmpty)
        #expect(await world.reporter.status() == Reporter.Status(lastSent: Self.later, waiting: nil))
    }

    @Test func postsOnlyKindsTheEndpointAccepts() async throws {
        let world = World(on: Self.both, transport: FakeReportTransport(discovery: .accepts([.usage], maxBytes: 65536)))
        try world.outbox.add(try world.report(.crash, made: Self.since))
        try world.outbox.add(try world.report(.usage, made: Self.since))
        try await world.round()
        #expect(try world.transport.bodies.map { try ReportEnvelope.decode($0).kind } == [.usage])
        #expect(try world.outbox.pending().map(\.kind) == [.crash])
        #expect(await world.reporter.status().waiting == .notTaken)
    }

    @Test func postsAtMost20ARoundOneSecondApart() async throws {
        let world = World()
        for index in 0..<20 {
            try world.outbox.add(try world.report(.hang, made: Self.since.addingTimeInterval(Double(index))))
        }
        for index in 0..<5 {
            try world.outbox.add(try world.report(.crash, made: Self.since.addingTimeInterval(Double(index) - 2.5)))
        }
        let oldest = try world.outbox.pending().map(\.id)
        let round = Task { await world.reporter.round() }
        for posted in 1..<20 {
            let paused = try await Waiting.until(on: ContinuousClock(), timeout: .seconds(10), every: .milliseconds(1))
            {
                world.clock.sleepers == 1
            }
            #expect(paused && world.transport.bodies.count == posted)
            world.clock.advance(by: .seconds(1))
        }
        await round.value
        #expect(world.transport.bodies.count == 20)
        #expect(try world.transport.bodies.map { try ReportEnvelope.decode($0).id } == Array(oldest.prefix(20)))
        #expect(try world.outbox.pending().count == 5)
    }

    @Test func dropsARefusedReport() async throws {
        let world = World(on: Self.both, transport: FakeReportTransport(outcomes: [.refused(400), .stored]))
        try world.outbox.add(try world.report(.usage, made: Self.since))
        try world.outbox.add(try world.report(.hang, made: Self.since.addingTimeInterval(1)))
        try await world.round()
        #expect(try world.outbox.pending().isEmpty && world.outbox.sent().map(\.kind) == [.hang])
        #expect(world.logged.value.contains { $0.contains("refused a usage report with 400") })
    }

    @Test func dropsAFileThatFailsItsCheck() async throws {
        let world = World(on: Self.both)
        var report = try world.report(.usage, made: Self.since)
        var object = try #require(try JSONSerialization.jsonObject(with: report.data) as? [String: Any])
        object["home"] = "/Users/janeappleseed"
        report.data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        world.outbox.plant(report)
        try await world.round()
        #expect(try world.transport.bodies.isEmpty && world.outbox.pending().isEmpty)
        #expect(world.logged.value.contains { $0.contains("failed its check") })
    }

    @Test(arguments: [
        (ReportSendOutcome.wait(.seconds(3600)), 3600.0), (.wait(.seconds(7 * 86400)), 86400), (.wait(nil), 86400),
    ])
    func waitsForRetryAfterCappedAt24Hours(_ outcome: ReportSendOutcome, _ seconds: TimeInterval) async throws {
        let world = World(on: Self.both, transport: FakeReportTransport(outcomes: [outcome]))
        try world.outbox.add(try world.report(.usage, made: Self.since))
        try world.outbox.add(try world.report(.hang, made: Self.since.addingTimeInterval(1)))
        try await world.round()
        #expect(world.transport.bodies.count == 1)
        #expect(world.outbox.savedState?.retryAfter == Self.later.addingTimeInterval(seconds))
        world.now.withLock { $0 = $0.addingTimeInterval(seconds - 1) }
        try await world.round()
        #expect(world.transport.requests == 2)
        world.transport.outcomes = [.stored]
        world.now.withLock { $0 = $0.addingTimeInterval(1) }
        try await world.round()
        #expect(try world.transport.bodies.count == 3 && world.outbox.pending().isEmpty)
        let discovery = World(on: Self.both, transport: FakeReportTransport(discovery: .wait(.seconds(600))))
        try discovery.outbox.add(try discovery.report(.usage, made: Self.since))
        try await discovery.round()
        #expect(discovery.outbox.savedState?.retryAfter == Self.later.addingTimeInterval(600))
    }

    @Test func dropsTheOldestPastTheCaps() async throws {
        let world = World(on: Self.both, transport: FakeReportTransport(discovery: .missing))
        for index in 0..<23 {
            try world.outbox.add(try world.report(.hang, made: Self.since.addingTimeInterval(Double(index))))
        }
        for index in 0..<9 {
            try world.outbox.add(try world.report(.usage, made: Self.since.addingTimeInterval(Double(index))))
        }
        try await world.round()
        let pending = try world.outbox.pending()
        #expect(pending.filter { $0.kind == .hang }.count == 20 && pending.filter { $0.kind == .usage }.count == 7)
        #expect(pending.map(\.date).min() == Self.since.addingTimeInterval(2))
    }

    @Test func keepsThirtyDaysOfIncidents() async throws {
        let world = World(transport: FakeReportTransport(discovery: .missing))
        world.crash("after.ips", try Self.planted())
        try await world.round()
        #expect(world.outbox.savedState?.incidents.keys.sorted() == ["5EED0000-1234-4567-89AB-CDEF01234567"])
        world.now.withLock { $0 = $0.addingTimeInterval(31 * 86400) }
        try await world.round()
        #expect(world.outbox.savedState?.incidents.isEmpty == true)
    }

    @Test func runsOneRoundAtATime() async throws {
        let world = World()
        world.crash("after.ips", try Self.planted())
        world.crash("second.ips", try Self.planted(incident: "22222222-0000-4000-8000-000000000002"))
        async let first: Void = world.round()
        async let second: Void = world.round()
        _ = try await (first, second)
        #expect(world.transport.bodies.count == 2 && world.transport.discoveries == 1)
        #expect(try Set(world.transport.bodies.map { try ReportEnvelope.decode($0).crash?.incident }).count == 2)
    }

    @Test func startsAndStopsHangsWithTheCrashSwitch() async throws {
        let world = World(on: [:])
        await world.reporter.switchChanged(.crashReports)
        #expect(world.hangs.starts == 0)
        world.switches.set(.crashReports, on: true, at: Self.since)
        await world.reporter.switchChanged(.crashReports)
        #expect(world.hangs.isReading && world.hangs.starts == 1)
        world.hangs.deliver(
            HangReading(
                bundleIdentifier: "com.osmates.OSMates", applicationVersion: "0.1.0", start: Self.crashed, seconds: 2,
                threads: [], binaries: []))
        let made = try await Waiting.until(on: ContinuousClock(), timeout: .seconds(10), every: .milliseconds(1)) {
            try world.outbox.pending().count == 1
        }
        #expect(try made && world.envelopes().first?.hang?.milliseconds == 2000)
        world.switches.set(.crashReports, on: false, at: Self.later)
        await world.reporter.switchChanged(.crashReports)
        #expect(try !world.hangs.isReading && world.hangs.stops == 1 && world.outbox.pending().isEmpty)
    }
}
