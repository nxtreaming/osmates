import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// osmatesd's daily export into a folder, on a clock the test moves (ADR-0196).
@Suite(.timeLimit(.minutes(1))) struct AuditExportSchedulerTests {
    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let clock = TestClock()
    let sleeps = ManualClock()
    let trail: AuditTrail
    let files = FakeAuditExportFiles()
    let settings = FakeAuditExportSettings()
    let policy = FakeManagedPolicySource()
    let edition = FakeEditionSource(.pro())
    let recorder = FakeAuditRecorder()

    static let folder = "/Users/dat/Audit"
    static let day = Duration.seconds(24 * 60 * 60)

    init() {
        let clock = clock
        trail = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "abc", version: "1.0", processIdentifier: 4242, account: "dat"),
            now: { clock.now })
    }

    func scheduler() -> AuditExportScheduler {
        let trail = trail
        let reader = AuditReader(
            store: store, heads: heads, snapshot: { await trail.snapshot() }, now: { [clock] in clock.now })
        return AuditExportScheduler(
            exporter: AuditExporter(audit: reader, version: "0.9.0", now: { [clock] in clock.now }), files: files,
            settings: settings, policy: OrganizationPolicy.over(policy), home: "/Users/dat",
            editions: Editions.over(edition, now: { [clock] in clock.now }), recorder: recorder,
            forbidden: ["/Users/dat/Library/Application Support/OSMates/"], clock: sleeps,
            now: { [clock] in clock.now })
    }

    func record(_ op: String) async throws {
        clock.advance(minutes: 1)
        let ticket = try await trail.begin(
            AuditCall(op: op, machine: AuditMachine(name: "dev")), by: AuditActor(kind: .cli, session: "600@1"),
            tool: nil)
        await trail.end(ticket, .ok, detail: [:])
    }

    func readings(in folder: String = folder) -> [AuditExportReading] {
        files.files(in: folder).sorted { $0.key < $1.key }.map { AuditExportReading.read($0.value, name: $0.key) }
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await condition())
    }

    @Test func exportsNothingWithoutAFolder() async throws {
        await trail.open()
        let schedule = scheduler()
        #expect(await schedule.tick() == .seconds(60 * 60))
        #expect(files.files(in: Self.folder).isEmpty)
        #expect(try await schedule.auditExportSchedule() == AuditExportScheduleStatus(folder: nil, keep: 30))
    }

    @Test func exportsDailyEachGoingOnFromTheOneBefore() async throws {
        await trail.open()
        try await record("info")
        let schedule = scheduler()
        let set = try await schedule.changeAuditExportSchedule(AuditExportChange(folder: Self.folder, keep: 7))
        #expect(set.folder == Self.folder && set.keep == 7 && set.next == clock.now)
        #expect(await schedule.tick() == .seconds(60 * 60))
        let first = try #require(readings().first)
        #expect(first.problems.isEmpty, "\(first.problems)")
        #expect(first.chain.first == 1 && first.header?.after == nil)
        // Not due again until a day has passed.
        clock.advance(minutes: 60)
        #expect(await schedule.tick() == .seconds(60 * 60))
        #expect(readings().count == 1)
        try await record("stop")
        clock.advance(minutes: 23 * 60)
        _ = await schedule.tick()
        let both = readings()
        #expect(both.count == 2)
        let second = try #require(both.last)
        #expect(second.problems.isEmpty, "\(second.problems)")
        #expect(second.header?.after == first.chain.last)
        #expect(second.chain.prev == first.chain.hash, "the second export's first record follows the first's last")
        let status = try await schedule.auditExportSchedule()
        #expect(status.last?.outcome == .exported && status.last?.records == second.records)
        #expect(status.next == clock.now.addingTimeInterval(24 * 60 * 60))
        #expect(settings.auditExportProgress.exported == second.chain.end)
        let runs = recorder.notes.compactMap { if case .auditExport(let run) = $0 { run } else { nil } }
        #expect(runs.map(\.outcome) == [.exported, .exported] && runs.last?.file == status.last?.file)
    }

    @Test func keepsTheNewestExportsOnly() async throws {
        await trail.open()
        for name in ["osmates-audit-2026-01-01T00-00-00Z.jsonl", "osmates-audit-2026-01-02T00-00-00Z.jsonl"] {
            files.put(name, in: Self.folder)
        }
        files.put("notes.txt", in: Self.folder)
        settings.setAuditExport(AuditExportSetting(folder: Self.folder, keep: 2))
        _ = await scheduler().tick()
        let names = files.files(in: Self.folder).keys.sorted()
        #expect(names.count == 3 && names.contains("notes.txt"))
        #expect(!names.contains("osmates-audit-2026-01-01T00-00-00Z.jsonl"))
        #expect(settings.auditExportProgress.last?.removed == ["osmates-audit-2026-01-01T00-00-00Z.jsonl"])
    }

    @Test func aFolderOfItsOwnStartsAgainFromTheFirstRecord() async throws {
        await trail.open()
        try await record("info")
        settings.setAuditExport(AuditExportSetting(folder: Self.folder))
        let schedule = scheduler()
        _ = await schedule.tick()
        settings.setAuditExport(AuditExportSetting(folder: "/Users/dat/Other"))
        _ = await schedule.tick()
        #expect(readings(in: "/Users/dat/Other").first?.chain.first == 1)
    }

    @Test func anEditionWithoutTheExportRunsNone() async throws {
        await trail.open()
        edition.set(.free(.account))
        let schedule = scheduler()
        await #expect(throws: ServiceError.editionRequired(.auditExport, .free(.account))) {
            try await schedule.changeAuditExportSchedule(AuditExportChange(folder: Self.folder))
        }
        settings.setAuditExport(AuditExportSetting(folder: Self.folder))
        _ = await schedule.tick()
        #expect(files.files(in: Self.folder).isEmpty)
        let last = try #require(settings.auditExportProgress.last)
        #expect(last.outcome == .refused && last.reason?.contains("needs OSMates Team") == true)
        // Turning it off needs no edition.
        _ = try await schedule.changeAuditExportSchedule(AuditExportChange(off: true))
        #expect(settings.auditExport == nil)
    }

    @Test func theOrganizationsFolderWinsAndCantBeChanged() async throws {
        await trail.open()
        settings.setAuditExport(AuditExportSetting(folder: Self.folder, keep: 5))
        var managed = ManagedPolicy()
        managed.auditExportFolder = "~/Library/OrgAudit"
        policy.set(managed)
        let schedule = scheduler()
        let status = try await schedule.auditExportSchedule()
        #expect(status.folder == "/Users/dat/Library/OrgAudit" && status.keep == 5)
        #expect(status.managed == [.auditExportFolder])
        for change in [AuditExportChange(folder: "/tmp/elsewhere"), AuditExportChange(off: true)] {
            await #expect(throws: ServiceError.managedByOrganization(ManagedRefusal(.auditExportFolder))) {
                try await schedule.changeAuditExportSchedule(change)
            }
        }
        _ = try await schedule.changeAuditExportSchedule(AuditExportChange(keep: 9))
        #expect(settings.auditExport?.keep == 9)
        managed.auditExportKeep = 12
        policy.set(managed)
        await #expect(throws: ServiceError.managedByOrganization(ManagedRefusal(.auditExportKeep))) {
            try await schedule.changeAuditExportSchedule(AuditExportChange(keep: 3))
        }
        _ = await schedule.tick()
        #expect(readings(in: "/Users/dat/Library/OrgAudit").count == 1)
        #expect(files.files(in: Self.folder).isEmpty)
    }

    @Test func refusesFoldersItCantTake() async throws {
        let schedule = scheduler()
        for folder in ["Audit", "/Users/dat/Library/Application Support/OSMates/Audit"] {
            await #expect(throws: ServiceError.self) {
                try await schedule.changeAuditExportSchedule(AuditExportChange(folder: folder))
            }
        }
        await #expect(throws: ServiceError.self) {
            try await schedule.changeAuditExportSchedule(AuditExportChange(keep: 3))
        }
        #expect(settings.auditExport == nil)
    }

    @Test func triesAgainAnHourAfterAFolderItCouldNotWrite() async throws {
        await trail.open()
        files.refuse(Self.folder)
        settings.setAuditExport(AuditExportSetting(folder: Self.folder))
        let schedule = scheduler()
        _ = await schedule.tick()
        let failed = try #require(settings.auditExportProgress.last)
        #expect(failed.outcome == .failed && failed.reason?.contains("no attached volume") == true)
        #expect(try await schedule.auditExportSchedule().next == clock.now.addingTimeInterval(60 * 60))
        files.allow(Self.folder)
        clock.advance(minutes: 30)
        _ = await schedule.tick()
        #expect(readings().isEmpty)
        clock.advance(minutes: 30)
        _ = await schedule.tick()
        #expect(readings().count == 1)
        #expect(files.writing.isEmpty, "the failed export left nothing")
    }

    @Test func aNewFolderTakesAnExportWithoutWaiting() async throws {
        await trail.open()
        settings.setAuditExport(AuditExportSetting(folder: Self.folder))
        let schedule = scheduler()
        await schedule.start()
        try await eventually { sleeps.sleepers == 1 }
        sleeps.advance(by: .seconds(60))
        try await eventually { readings().count == 1 }
        _ = try await schedule.changeAuditExportSchedule(AuditExportChange(folder: "/Users/dat/Other"))
        try await eventually { readings(in: "/Users/dat/Other").count == 1 }
        await schedule.stop()
    }

    @Test func runsOnItsClockOnceStarted() async throws {
        await trail.open()
        settings.setAuditExport(AuditExportSetting(folder: Self.folder))
        let schedule = scheduler()
        await schedule.start()
        try await eventually { sleeps.sleepers == 1 }
        sleeps.advance(by: .seconds(60))
        try await eventually { readings().count == 1 }
        try await eventually { sleeps.sleepers == 1 }
        clock.advance(minutes: 24 * 60)
        sleeps.advance(by: .seconds(60 * 60))
        try await eventually { readings().count == 2 }
        await schedule.stop()
    }
}
