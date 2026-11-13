import Foundation
import Testing

@testable import OSMatesDomain

// A day of usage statistics from the library, the trail and the day's crash reports (ADR-0126 point 7).
@Suite struct UsageDayTests {
    static let day = "2026-11-02"
    static let noon = ReportDay.interval(day).map { $0.start.addingTimeInterval(43200) } ?? .now
    static let host = HostDescription(
        model: "Mac16,11", chip: "Apple M4 Pro", memory: 24 << 30, performanceCores: 8, efficiencyCores: 4,
        macOS: "27.0.1", macOSBuild: "26A434", locale: "en_US", hypervisorSupport: true,
        virtualizationVersion: "308.1.7", isAdministrator: true)

    static func machine(
        _ name: String, _ system: GuestOperatingSystem, image: String? = nil, id: VirtualMachineID = VirtualMachineID()
    ) -> ListedMachine {
        ListedMachine(
            status: VirtualMachineStatus(id: id, name: name, state: .stopped),
            configuration: MachineConfiguration(
                id: id, name: name, operatingSystem: system, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
                network: nil, source: image.map { ImageSource(image: $0) }, account: GuestAccount(user: "jane")))
    }

    static func state(_ id: VirtualMachineID, _ state: VirtualMachineState, at offset: TimeInterval) -> AuditRecord {
        AuditRecord(
            seq: 1, time: AuditRecord.time(noon.addingTimeInterval(offset)), type: .event,
            machine: AuditMachine(id: id, name: "Acme Build Box"), op: "state",
            detail: ["state": AuditValue(state.rawValue)], prev: "")
    }

    static func make(
        _ machines: [ListedMachine], clonedFrom: [VirtualMachineID: String] = [:], records: [AuditRecord] = [],
        crashes: [ReportProcess] = []
    ) -> UsageDay {
        UsageDay.make(
            day: day, host: host, listing: LibraryListing(machines: machines), clonedFrom: clonedFrom,
            records: records, crashes: crashes)
    }

    @Test func countsStartsAndFailedStarts() {
        let box = Self.machine("acme-build-box", .linux, image: "debian-13")
        let records = [
            Self.state(box.id, .starting, at: 0), Self.state(box.id, .running, at: 1),
            Self.state(box.id, .stopped, at: 2), Self.state(box.id, .starting, at: 3),
            Self.state(box.id, .failed, at: 4), Self.state(box.id, .starting, at: 5),
            Self.state(box.id, .running, at: 6), Self.state(box.id, .failed, at: 7),
            Self.state(box.id, .starting, at: 86400),
        ]
        let usage = Self.make([box], records: records)
        #expect(
            usage.systems == [
                UsageDay.Machines(system: .linux, image: "debian-13", machines: 1, starts: 2, failedStarts: 1)
            ])
    }

    @Test func countsLibraryMachinesBySystemAndCatalogImage() {
        let usage = Self.make([
            Self.machine("a", .linux, image: "debian-13"), Self.machine("b", .linux, image: "debian-13"),
            Self.machine("c", .linux, image: "fedora-44"), Self.machine("d", .linux, image: "my-own.qcow2"),
            Self.machine("e", .macOS), Self.machine("f", .windows),
        ])
        #expect(
            usage.systems.map { "\($0.system.rawValue)/\($0.image ?? "-")=\($0.machines)" } == [
                "linux/debian-13=2", "linux/fedora-44=1", "linux/other=1", "macOS/-=1", "windows/-=1",
            ])
    }

    @Test func countsFreeBSDMachinesUnderTheirOwnSystem() {
        let usage = Self.make([
            Self.machine("bsd", .freeBSD, image: GuestImage.freeBSDID), Self.machine("f", .windows),
        ])
        #expect(
            usage.systems.map { "\($0.system.rawValue)/\($0.image ?? "-")=\($0.machines)" } == [
                "windows/-=1", "freeBSD/-=1",
            ])
        #expect(!UsageDay.linuxImages.contains(GuestImage.freeBSDID))
    }

    @Test func givesADeletedCloneItsSourcesSystem() {
        let source = Self.machine("win", .windows)
        let clone = VirtualMachineID()
        let usage = Self.make(
            [source], clonedFrom: [clone: "win@clean"],
            records: [Self.state(clone, .starting, at: 0), Self.state(clone, .running, at: 5)])
        #expect(
            usage.systems == [UsageDay.Machines(system: .windows, image: nil, machines: 1, starts: 1, failedStarts: 0)])
    }

    @Test func putsAnUnknownMachineUnderUnknown() {
        let gone = VirtualMachineID()
        let usage = Self.make(
            [],
            records: [Self.state(gone, .starting, at: 0), Self.state(gone, .failed, at: 1)])
        #expect(
            usage.systems == [UsageDay.Machines(system: .unknown, image: nil, machines: 0, starts: 0, failedStarts: 1)])
    }

    @Test func countsCrashesFromTheReportsBody() throws {
        let worker = try ReportFixtures.text("planted.ips")
        let virtualization = try DiagnosticsFixtures.text(
            "user/com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips")
        let older = try ReportFixtures.worker { header, body in
            header["app_version"] = "0.0.9"
            body["bundleInfo"] = [
                "CFBundleIdentifier": "com.osmates.OSMates.Worker", "CFBundleShortVersionString": "0.0.9",
            ]
        }
        let otherDay = try ReportFixtures.worker { header, _ in header["timestamp"] = "2026-10-29 10:00:00.00 +0700" }
        let summaries = [worker, virtualization, older, otherDay].compactMap { ips -> CrashSummary? in
            guard case .summary(let summary, _, _) = CrashSummary.make(ips: ips, appVersion: "0.1.0") else {
                return nil
            }
            return summary
        }
        let crashes = UsageDay.crashes(summaries, on: "2026-10-27")
        #expect(crashes.sorted { $0.rawValue < $1.rawValue } == [.virtualization, .worker])
        var expected = UsageDay.Crashes()
        expected.worker = 1
        expected.virtualization = 1
        #expect(Self.make([], crashes: crashes).crashes == expected)
    }

    @Test func countsAnIncidentOnce() throws {
        let worker = try CrashSummaryTests.planted()
        #expect(UsageDay.crashes([worker, worker], on: worker.day) == [.worker])
    }

    @Test func roundsMemoryToGiB() {
        var host = Self.host
        for (bytes, gibibytes) in [
            (UInt64(24) << 30, 24), ((UInt64(16) << 30) - (100 << 20), 16), (UInt64(8) << 30, 8),
        ] {
            host.memory = bytes
            let usage = UsageDay.make(
                day: Self.day, host: host, listing: LibraryListing(), clonedFrom: [:], records: [], crashes: [])
            #expect(usage.memoryGiB == gibibytes)
        }
    }

    @Test func marksTruncatedPastTheCap() {
        let box = Self.machine("box", .linux, image: "ubuntu-26.04")
        let records = (0..<(ReportLimits.trailRecords + 2)).map {
            Self.state(box.id, $0.isMultiple(of: 2) ? .starting : .running, at: Double($0) / 10)
        }
        let usage = Self.make([box], records: records)
        #expect(usage.truncated)
        #expect(usage.systems.first?.starts == ReportLimits.trailRecords / 2)
        #expect(!Self.make([box], records: Array(records.prefix(10))).truncated)
    }

    @Test func makesCompleteDaysAfterTheSwitchsDayOnly() throws {
        let since = try #require(ReportDay.interval("2026-11-01")).start.addingTimeInterval(3600)
        let now = try #require(ReportDay.interval("2026-11-04")).start.addingTimeInterval(60)
        #expect(UsageDay.days(since: since, made: nil, now: now) == ["2026-11-02", "2026-11-03"])
        #expect(UsageDay.days(since: since, made: "2026-11-02", now: now) == ["2026-11-03"])
        #expect(UsageDay.days(since: since, made: "2026-11-03", now: now).isEmpty)
        #expect(UsageDay.days(since: since, made: nil, now: since.addingTimeInterval(3600)).isEmpty)
    }

    @Test func makesAtMostSevenDays() throws {
        let since = try #require(ReportDay.interval("2026-09-01")).start
        let now = try #require(ReportDay.interval("2026-11-04")).start.addingTimeInterval(60)
        #expect(
            UsageDay.days(since: since, made: "2026-10-01", now: now) == [
                "2026-10-28", "2026-10-29", "2026-10-30", "2026-10-31", "2026-11-01", "2026-11-02", "2026-11-03",
            ])
    }

    @Test func holdsNoMachineName() throws {
        let box = Self.machine("acme-build-box", .linux, image: "debian-13")
        let usage = Self.make(
            [box], records: [Self.state(box.id, .starting, at: 0), Self.state(box.id, .running, at: 1)])
        let text = String(
            decoding: try ReportEnvelope(app: ReportFixtures.app, mac: ReportMac(Self.host), usage: usage).encoded(),
            as: UTF8.self)
        for name in ["acme", "Acme Build Box", "jane", box.id.description] {
            #expect(!text.localizedCaseInsensitiveContains(name), "\(name)")
        }
    }

    @Test func encodesTheContractFixture() throws {
        let debian = Self.machine("acme-build-box", .linux, image: "debian-13")
        let windows = Self.machine("win", .windows)
        let clone = VirtualMachineID()
        let usage = Self.make(
            [
                debian, Self.machine("dev", .linux, image: "debian-13"), Self.machine("own", .linux, image: "x.img"),
                Self.machine("mac", .macOS), windows,
            ],
            clonedFrom: [clone: "win"],
            records: [
                Self.state(debian.id, .starting, at: 0), Self.state(debian.id, .running, at: 2),
                Self.state(debian.id, .stopped, at: 600), Self.state(debian.id, .starting, at: 700),
                Self.state(debian.id, .failed, at: 701), Self.state(clone, .starting, at: 800),
                Self.state(clone, .running, at: 830),
            ], crashes: [.worker, .virtualization])
        try ReportFixtures.hold(
            ReportEnvelope(
                id: try #require(UUID(uuidString: "C4E1A7B2-9D3F-4A60-8B15-2E7F90A1B3C4")), app: ReportFixtures.app,
                mac: ReportMac(Self.host), usage: usage),
            to: "usage.json")
    }
}
