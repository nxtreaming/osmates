import CryptoKit
import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// A report to a team built from host records holds no machine name, host name, path, address or guest's words, keeps a
// machine's identifier for one team only, and says what runs within the organization's keys (ADR-0239 point 7).
@Suite struct TeamMacReportMakeTests {
    static let key = SymmetricKey(data: Data(repeating: 7, count: 32))
    static let now = Date(timeIntervalSince1970: 1_796_600_000)
    // What a person, a guest or a disk image may have written: none of it may reach a report.
    static let planted = [
        "Jane", "jane", "Acme Build Box", "acme-build-box", "jane-mbp", "/Users", "Secret Project", "10.0.7.12",
        "fe80::1", "files.example", "private-templates", "Ubuntu 26.04 LTS", "6.8.0-41-generic", "Jane's MacBook",
        "02:1a:2b:3c:4d:5e", "021a2b3c4d5e", "disc.iso", "Volumes",
    ]
    static let macAddress = MACAddress("02:1a:2b:3c:4d:5e")

    static let host = HostDescription(
        model: "Mac16,10", chip: "Apple M4 Jane", memory: 24 << 30, performanceCores: 4, efficiencyCores: 6,
        macOS: "27.0.1", macOSBuild: "26A434", locale: "jane_JP", hypervisorSupport: true,
        virtualizationVersion: "308.1", isAdministrator: true)

    static func machine(
        _ name: String, _ system: GuestOperatingSystem = .linux, source: ImageSource? = nil,
        ephemeral: Bool = false, change: (inout MachineConfiguration) -> Void = { _ in }
    ) -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, hostName: "jane-mbp-\(name.count)", operatingSystem: system, cpuCount: 4,
            memorySize: 8 << 30, diskSize: 64 << 30, network: nil, source: source, account: GuestAccount(user: "jane"),
            isEphemeral: ephemeral, clipboard: .both,
            shares: [SharedFolder(name: "Secret Project", folder: URL(filePath: "/Users/jane/Secret Project"))],
            creator: "Jane's agent")
        machine.network = macAddress.map { .nat(macAddress: $0) }
        machine.guestHostName = "jane-mbp-guest"
        machine.disc = URL(filePath: "/Volumes/Secret Project/disc.iso")
        change(&machine)
        return machine
    }

    static let organizationRepositories = ManagedValue.array([.string("ghcr.io/acme/templates")])

    static func records(
        _ machines: [MachineConfiguration], policy: ManagedPolicy = .unmanaged,
        auditExport: AuditExportScheduleStatus? = nil, libraryFree: UInt64? = 187_400_000_000
    ) -> TeamMacReport.Records {
        TeamMacReport.Records(
            now: now, build: EditionBuild(version: "0.4.0", channel: "beta", released: nil),
            entitlement: Entitlement(edition: .team, basis: .account, features: []), host: host,
            libraryFree: libraryFree, secureEnclave: true, policy: policy, auditExport: auditExport,
            machines: machines)
    }

    static var library: [MachineConfiguration] {
        [
            machine(
                "Acme Build Box", .macOS,
                source: ImageSource(
                    image: "macos", build: "26A434", version: "27.0.1", installedOn: "27.0.1 (26A434) on jane-mbp")
            ) {
                $0.macOS = MacOSRecord(version: MacOSVersion(components: [27, 1]), reportedAt: now)
            },
            machine(
                "Jane's Debian", source: ImageSource(image: "debian-13", version: "Ubuntu 26.04 LTS on jane-mbp")),
            machine(
                "acme-build-box imported",
                source: ImageSource(
                    image: "linux", location: "https://files.example/jane/Secret Project.img", format: .qcow2)),
            machine("private pull", source: ImageSource(image: "jane-template")) {
                $0.pulledFrom = PulledImage(
                    reference: "ghcr.io/jane/private-templates:latest",
                    digest: "sha256:" + String(repeating: "e", count: 64),
                    pulledAt: now, publisher: "Jane")
            },
            machine("acme pull", source: ImageSource(image: "jane-template")) {
                $0.pulledFrom = PulledImage(
                    reference: "ghcr.io/acme/templates:v3", digest: "sha256:" + String(repeating: "f", count: 64),
                    pulledAt: now, signedBy: String(repeating: "9", count: 64), publisher: "Jane")
            },
            machine("Jane's PC", .windows, source: ImageSource(image: "windows-import")) {
                $0.imported = ImportRecord(
                    from: "/Users/jane/Secret Project/Jane's PC.vmdk", format: .vmdkSparse, identity: .kept,
                    leftBehind: [], bitLocker: false)
            },
            machine("throwaway jane", .freeBSD, ephemeral: true),
        ]
    }

    @Test func holdsNothingAPersonOrAGuestWrote() throws {
        let policy = ManagedPolicy(values: [
            "AuditExportFolder": .string("/Users/jane/Secret Project/audit"),
            "EgressRules": .array([.string("files.example"), .string("10.0.7.12")]),
            "ImageRepositories": Self.organizationRepositories,
        ])
        let status = AuditExportScheduleStatus(
            folder: "/Users/jane/Secret Project/audit", keep: 30,
            last: AuditExportRun(
                time: Self.now, outcome: .failed, folder: "/Users/jane/Secret Project/audit",
                reason: "jane-mbp refused"))
        let report = TeamMacReport.make(
            from: Self.records(Self.library, policy: policy, auditExport: status), key: Self.key)
        try report.check()
        let text = String(decoding: try report.encoded(), as: UTF8.self)
        for word in Self.planted {
            #expect(!text.contains(word), "\(word) reached the report: \(text)")
        }
        for machine in Self.library {
            #expect(!text.lowercased().contains(machine.id.description.lowercased()))
        }
    }

    // A temporary machine is a count alone: neither its identifier nor its system goes.
    @Test func countsEphemeralMachinesAndListsTheRest() throws {
        let report = TeamMacReport.make(from: Self.records(Self.library), key: Self.key)
        #expect(report.ephemeralMachines == 1)
        #expect(report.machines.count == 6)
        #expect(report.machines.map(\.id) == report.machines.map(\.id).sorted())
        let ephemeral = try #require(Self.library.first { $0.isEphemeral })
        let text = String(decoding: try report.encoded(), as: UTF8.self)
        #expect(!text.contains(TeamMacReport.identifier(of: ephemeral.id, key: Self.key)))
        #expect(!report.machines.contains { $0.system == .freebsd })
    }

    @Test func aMachinesIdentifierHoldsForOneTeamAndKey() {
        let machine = Self.machine("a")
        let first = TeamMacReport.identifier(of: machine.id, key: Self.key)
        #expect(first == TeamMacReport.identifier(of: machine.id, key: Self.key))
        #expect(first.wholeMatch(of: /[0-9a-f]{64}/) != nil)
        #expect(
            first != TeamMacReport.identifier(of: machine.id, key: SymmetricKey(data: Data(repeating: 8, count: 32))))
    }

    @Test func versionsComeFromHostRecordsInTheirPattern() {
        let report = TeamMacReport.make(from: Self.records(Self.library), key: Self.key)
        let bySystem = Dictionary(grouping: report.machines, by: \.system)
        #expect(bySystem[.macos]?.first?.version == "27.1")
        #expect(report.machines.first { $0.catalogImage == "debian-13" }?.version == nil)
        let restore = Self.machine(
            "m", .macOS, source: ImageSource(image: "macos", build: "26A434", version: "27.0.1"))
        #expect(TeamMacReport.version(of: restore) == "27.0.1 (26A434)")
    }

    @Test func eachSourceIsItsKindAndOnlyTheOrganizationsImageGoes() throws {
        let policy = ManagedPolicy(values: ["ImageRepositories": Self.organizationRepositories])
        let origins = Self.library.dropLast().map { TeamMacReport.origin(of: $0, policy: policy) }
        #expect(origins.map(\.source) == [.restoreImage, .catalog, .import, .registry, .registry, .import])
        #expect(origins[0].catalogImage == nil)
        #expect(origins[1].catalogImage == "debian-13")
        #expect(origins[3] == TeamMacReport.Origin(source: .registry))
        #expect(
            origins[4].image
                == TeamMacReport.Image(
                    repository: "ghcr.io/acme/templates", digest: "sha256:" + String(repeating: "f", count: 64),
                    signerKeyID: String(repeating: "9", count: 64)))
        #expect(
            TeamMacReport.origin(of: Self.library[4], policy: .unmanaged) == TeamMacReport.Origin(source: .registry))
        var imported = Self.machine("imported", .windows, source: ImageSource(image: "windows-import"))
        imported.imported = ImportRecord(
            from: "Jane's PC", format: .vmdkSparse, identity: .kept, leftBehind: [], bitLocker: false)
        #expect(TeamMacReport.origin(of: imported, policy: .unmanaged).source == .import)
        #expect(
            TeamMacReport.origin(of: Self.machine("none"), policy: .unmanaged) == TeamMacReport.Origin(source: .other))
    }

    @Test func saysWhatRunsWithinTheKeys() {
        let open = TeamMacReport.make(from: Self.records([Self.machine("a")]), key: Self.key).machines[0]
        #expect(open.egress == .open && open.shares && open.clipboard == .both)
        let policy = ManagedPolicy(values: [
            "AllowShares": .boolean(false), "AllowClipboard": .boolean(false), "RequiredEgress": .string("blocked"),
        ])
        let narrowed = TeamMacReport.make(from: Self.records([Self.machine("a")], policy: policy), key: Self.key)
        #expect(narrowed.machines[0].egress == .blocked)
        #expect(!narrowed.machines[0].shares)
        #expect(narrowed.machines[0].clipboard == .off)
        #expect(narrowed.managedKeys.map(\.name) == [.allowShares, .allowClipboard, .requiredEgress])
        var sandbox = Self.machine("sandbox")
        sandbox.preset = .agentSandbox
        #expect(TeamMacReport.make(from: Self.records([sandbox]), key: Self.key).machines[0].sandbox == .agentSandbox)
    }

    @Test func aKeysHashIsOfItsValueAlone() {
        var entry = ManagedEntry(key: .allowShares, allowed: false)
        let hash = TeamMacReport.digest(of: entry)
        entry.setting = "other words"
        #expect(TeamMacReport.digest(of: entry) == hash)
        #expect(TeamMacReport.digest(of: ManagedEntry(key: .allowShares, allowed: true)) != hash)
    }

    @Test func roundsTheMacsFigures() throws {
        let report = TeamMacReport.make(from: Self.records([Self.machine("a")]), key: Self.key)
        #expect(report.libraryFreeGB == 180)
        #expect(report.memoryGiB == 24)
        #expect(report.macOS == "27.0.1 (26A434)")
        #expect(report.model == "Mac16,10")
        #expect(report.secureEnclave)
        #expect(report.app == TeamMacReport.App(version: "0.4.0", channel: .beta))
        #expect(report.edition == .team)
        #expect(report.machines[0].memoryMiB == 8192 && report.machines[0].diskGiB == 64)
        #expect(TeamMacReport.make(from: Self.records([], libraryFree: nil), key: Self.key).libraryFreeGB == 0)
        let uuid = try #require(UUID(uuidString: report.id))
        let milliseconds = withUnsafeBytes(of: uuid.uuid) { $0.prefix(6).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
        #expect(milliseconds == 1_796_598_000_000)
    }

    @Test func givesTheAuditExportOnlyWhileAFolderIsSet() {
        let run = AuditExportRun(time: Self.now, outcome: .exported, folder: "/Volumes/Audit")
        let set = AuditExportScheduleStatus(folder: "/Volumes/Audit", keep: 30, last: run)
        #expect(
            TeamMacReport.make(from: Self.records([], auditExport: set), key: Self.key).auditExport
                == TeamMacReport.AuditExport(lastDay: ReportDay.text(Self.now), ok: true))
        let failed = AuditExportScheduleStatus(
            folder: "/Volumes/Audit", keep: 30,
            last: AuditExportRun(time: Self.now, outcome: .failed, folder: "/Volumes/Audit"))
        #expect(TeamMacReport.make(from: Self.records([], auditExport: failed), key: Self.key).auditExport?.ok == false)
        let off = AuditExportScheduleStatus(folder: nil, keep: 30, last: run)
        #expect(TeamMacReport.make(from: Self.records([], auditExport: off), key: Self.key).auditExport == nil)
    }

    @Test func leavesMachinesPastTheMostOut() throws {
        let machines = (0..<(TeamMacReport.maximumMachines + 4)).map { Self.machine("m\($0)") }
        let report = TeamMacReport.make(from: Self.records(machines), key: Self.key)
        #expect(report.machines.count == TeamMacReport.maximumMachines)
        try report.check()
        #expect(try report.encoded().count <= TeamMacReport.maximumBytes)
    }

    // The value an organization's OrganizationTeam names goes as a hash, as every other key's does.
    @Test func theTeamsKeyGoesAsAHash() {
        let policy = ManagedPolicy(values: ["OrganizationTeam": .string(TeamMacReportSamples.team.rawValue)])
        let report = TeamMacReport.make(from: Self.records([], policy: policy), key: Self.key)
        #expect(report.managedKeys.map(\.name) == [.organizationTeam])
        let text = String(decoding: (try? report.encoded()) ?? Data(), as: UTF8.self)
        #expect(!text.contains(TeamMacReportSamples.team.rawValue))
    }
}
