import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// A report to a team holds only what its bounds and patterns allow, which are the account service's, and the kept file
// only what the encoder writes (ADR-0239).
@Suite struct TeamMacReportTests {
    static func refused(_ change: (inout TeamMacReport) -> Void) -> TeamMacReportProblem? {
        var report = TeamMacReportSamples.full
        change(&report)
        do throws(TeamMacReportProblem) {
            try report.check()
            return nil
        } catch {
            return error
        }
    }

    @Test func theSamplesPass() throws {
        try TeamMacReportSamples.full.check()
        try TeamMacReportSamples.minimal.check()
    }

    // The members of the account service's report, and no other.
    @Test func encodesTheServicesMembersWithSortedKeys() throws {
        let data = try TeamMacReportSamples.full.encoded()
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(
            Set(object.keys) == [
                "id", "app", "edition", "macos", "model", "memory_gib", "library_free_gb", "secure_enclave",
                "managed_keys", "managed_problems", "audit_export", "ephemeral_machines", "machines",
            ])
        let machines = try #require(object["machines"] as? [[String: Any]])
        #expect(
            Set(machines.flatMap(\.keys)) == [
                "id", "system", "version", "source", "catalog_image", "image", "egress", "shares", "clipboard",
                "sandbox", "cpus", "memory_mib", "disk_gib",
            ])
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.hasPrefix("{\"app\":"))
        for value in [
            "\"system\":\"macos\"", "\"source\":\"restore_image\"", "\"clipboard\":\"to_guest\"",
            "\"sandbox\":\"agent_sandbox\"", "\"channel\":\"beta\"", "\"signer_key_id\"", "\"value_sha256\"",
        ] {
            #expect(text.contains(value), "\(value)")
        }
    }

    @Test func theKeptFileReadsBackOnlyAsItsOwnEncoding() throws {
        let data = try TeamMacReportSamples.full.encoded()
        #expect(try TeamMacReport.decode(data) == TeamMacReportSamples.full)
        let pretty = try JSONEncoder.sortedPretty().encode(TeamMacReportSamples.full)
        #expect(throws: TeamMacReportProblem.notItsEncoding) { try TeamMacReport.decode(pretty) }
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["name"] = "Jane's MacBook Pro"
        let extra = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        #expect(throws: TeamMacReportProblem.notItsEncoding) { try TeamMacReport.decode(extra) }
        #expect(throws: TeamMacReportProblem.tooLarge(TeamMacReport.maximumBytes + 1)) {
            try TeamMacReport.decode(Data(count: TeamMacReport.maximumBytes + 1))
        }
    }

    // Its time is the hour's start, as the service keeps a report's time, never the minute the round ran.
    @Test func anIDIsAVersion7UUIDOfItsHour() throws {
        let now = Date(timeIntervalSince1970: 1_796_600_000.123)
        let id = TeamMacReport.newID(at: now)
        #expect(Self.refused { $0.id = id } == nil)
        let uuid = try #require(UUID(uuidString: id))
        let milliseconds = withUnsafeBytes(of: uuid.uuid) { bytes in
            bytes.prefix(6).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }
        #expect(milliseconds == 1_796_598_000_000)
        #expect(TeamMacReport.newID(at: now) != id)
        #expect(Self.refused { $0.id = UUID().uuidString.lowercased() } != nil)
        #expect(Self.refused { $0.id = id.uppercased() } != nil)
    }

    @Test func aVersionTakesNumbersAndABuildOnly() {
        for version in ["27.0.1", "27.0.1 (26A434)", "13", "11.4.2.1"] {
            #expect(Self.refused { $0.machines[0].version = version } == nil, "\(version)")
            #expect(Self.refused { $0.macOS = version } == nil, "\(version)")
        }
        for version in ["Ubuntu 26.04 LTS", "27.0.1 (jane-mbp)x", "13; rm", "/Users/jane", "10.0.0.2 ", "1.2.3.4.5"] {
            #expect(Self.refused { $0.machines[0].version = version } != nil, "\(version)")
            #expect(Self.refused { $0.macOS = version } != nil, "\(version)")
        }
    }

    @Test func aCatalogImageIsOneOSMatesShipsAndGoesWithACatalogSource() {
        #expect(Self.refused { $0.machines[1].catalogImage = "my-own.qcow2" } != nil)
        #expect(Self.refused { $0.machines[1].catalogImage = "acme-golden-1" } != nil)
        #expect(
            Self.refused { $0.machines[0].catalogImage = "debian-13" }
                == .field("machines[0].catalog_image", "goes with a catalog source alone"))
    }

    @Test func anImageGoesWithARegistrysSourceAlone() {
        #expect(Self.refused { $0.machines[2].source = .other } != nil)
        #expect(Self.refused { $0.machines[2].image?.signerKeyID = nil } == nil)
        #expect(Self.refused { $0.machines[2].image = nil } == nil)
        #expect(Self.refused { $0.machines[2].image?.repository = "ghcr.io/acme/templates:latest" } != nil)
        #expect(Self.refused { $0.machines[2].image?.repository = "ghcr.io/Jane/templates" } != nil)
        #expect(Self.refused { $0.machines[2].image?.digest = "latest" } != nil)
        #expect(Self.refused { $0.machines[2].image?.signerKeyID = "Jane's key" } != nil)
    }

    @Test func boundsHold() {
        #expect(Self.refused { $0.libraryFreeGB = 185 } == .field("library_free_gb", "is not in steps of 10"))
        #expect(Self.refused { $0.model = "Jane's Mac" } != nil)
        #expect(Self.refused { $0.memoryGiB = 0 } != nil)
        #expect(Self.refused { $0.app.version = "0.4.0 (jane)" } != nil)
        #expect(Self.refused { $0.app.version = "1" } != nil)
        #expect(Self.refused { $0.machines[0].cpus = 0 } != nil)
        #expect(Self.refused { $0.machines[0].memoryMiB = 0 } != nil)
        #expect(Self.refused { $0.machines[0].diskGiB = 2_000_000 } != nil)
        #expect(Self.refused { $0.machines[0].id = "jane-mbp" } != nil)
        #expect(Self.refused { $0.machines[1].id = $0.machines[0].id } == .field("machines", "names a machine twice"))
        #expect(
            Self.refused { $0.managedKeys.append($0.managedKeys[0]) } == .field("managed_keys", "names a key twice"))
        #expect(Self.refused { $0.auditExport?.lastDay = "2026-13-40" } != nil)
        let machine = TeamMacReportSamples.full.machines[1]
        #expect(
            Self.refused { report in
                report.machines = (0...TeamMacReport.maximumMachines).map { index in
                    var copy = machine
                    copy.id = String(format: "%064x", index)
                    return copy
                }
            } == .field("machines", "holds more than \(TeamMacReport.maximumMachines)"))
    }

    @Test func aTeamIDIsTheServicesTypeID() {
        #expect(AccountTeamID("team_01jbvh7pn9e3sv4bzq4rqk4kzh") != nil)
        let refused = [
            "team_81jbvh7pn9e3sv4bzq4rqk4kzh", "team_01JBVH7PN9E3SV4BZQ4RQK4KZH", "acct_01jbvh7pn9e3sv4bzq4rqk4kzh",
            "team_01jbvh7pn9e3sv4bzq4rqk4kz", "Acme",
        ]
        for text in refused {
            #expect(AccountTeamID(text) == nil, "\(text)")
        }
    }
}
