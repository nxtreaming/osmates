import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// A report to a team holds only what its bounds and patterns allow, and the pending file only what the encoder writes
// (ADR-0239).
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

    @Test func encodesTheAPIsNamesWithSortedKeys() throws {
        let text = String(decoding: try TeamMacReportSamples.full.encoded(), as: UTF8.self)
        for name in [
            "\"audit_export\"", "\"ephemeral_machines\"", "\"omitted_machines\"", "\"library_free_gb\"",
            "\"memory_gib\"", "\"secure_enclave\"", "\"macos\"",
        ] {
            #expect(text.contains(name), "\(name)")
        }
        #expect(text.hasPrefix("{\"app\":"))
        #expect(!text.contains("\"auditExport\""))
    }

    @Test func thePendingFileReadsBackOnlyAsItsOwnEncoding() throws {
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

    @Test func aMachineVersionTakesNumbersAndABuildOnly() {
        for version in ["27.0.1", "27.0.1 (26A434)", "13", "11.4.2.1"] {
            #expect(Self.refused { $0.machines[0].version = version } == nil, "\(version)")
        }
        for version in ["Ubuntu 26.04 LTS", "27.0.1 (jane-mbp)x", "13; rm", "/Users/jane", "10.0.0.2 ", "1.2.3.4.5"] {
            #expect(Self.refused { $0.machines[0].version = version } != nil, "\(version)")
        }
    }

    @Test func aCatalogImageIsOneOSMatesShips() {
        #expect(Self.refused { $0.machines[1].source.image = "my-own.qcow2" } != nil)
        #expect(Self.refused { $0.machines[1].source.image = "acme-golden-1" } != nil)
        #expect(Self.refused { $0.machines[0].source.image = "macos-xcode" } == nil)
    }

    @Test func aReferenceGoesWithARegistrysSourceAlone() {
        #expect(Self.refused { $0.machines[2].source.kind = .other } != nil)
        #expect(Self.refused { $0.machines[2].source.signer = nil } == nil)
        #expect(Self.refused { $0.machines[2].source.reference = nil } != nil)
        #expect(
            Self.refused {
                $0.machines[2].source.reference = nil
                $0.machines[2].source.signer = nil
            } == nil)
        #expect(Self.refused { $0.machines[2].source.reference = "ghcr.io/acme/templates:latest" } != nil)
        #expect(Self.refused { $0.machines[0].source.signer = String(repeating: "d", count: 64) } != nil)
    }

    @Test func boundsHold() {
        #expect(Self.refused { $0.mac.libraryFreeGB = 185 } == .field("mac.library_free_gb", "is not in steps of 10"))
        #expect(Self.refused { $0.mac.model = "Jane's Mac" } != nil)
        #expect(Self.refused { $0.mac.macOS = "macOS 27" } != nil)
        #expect(Self.refused { $0.app.version = "0.4.0 (jane)" } != nil)
        #expect(Self.refused { $0.machines[0].cpus = 0 } != nil)
        #expect(Self.refused { $0.machines[0].id = "jane-mbp" } != nil)
        #expect(Self.refused { $0.machines[1].id = $0.machines[0].id } == .field("machines", "names a machine twice"))
        #expect(Self.refused { $0.policy.keys.append($0.policy.keys[0]) } == .field("policy.keys", "names a key twice"))
        #expect(Self.refused { $0.omittedMachines = 0 } != nil)
        #expect(Self.refused { $0.day = "2026-13-40" } != nil)
        #expect(Self.refused { $0.id = "0193A6F2-5B7C-7D1E-8F00-123456789ABC" } != nil)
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
