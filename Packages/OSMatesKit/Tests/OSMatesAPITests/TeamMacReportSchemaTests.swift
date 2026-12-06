import Foundation
import OSMatesAPI
import OSMatesDomain
import OSMatesTesting
import Testing

// A report to a team meets the schema the reference publishes for it, which names exactly what it encodes and holds a
// guest's words out of every string (ADR-0239).
@Suite struct TeamMacReportSchemaTests {
    static func file() throws -> APIDocument.File {
        try APIDocument.File.teamMacReport(in: .commandLine)
    }

    static func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func isAValueFileOfItsOwn() throws {
        let file = try Self.file()
        #expect(file.name == "team-mac-report" && file.form == .value)
        #expect(file.path.hasSuffix("/OSMates/TeamReport/report.json"))
    }

    @Test func eachSampleMeetsTheSchemaStrictly() throws {
        let validator = try SchemaValidator(try Self.file().schema)
        for report in [TeamMacReportSamples.full, TeamMacReportSamples.minimal] {
            let violations = try validator.violations(of: try report.encoded(), mode: .strict)
            #expect(violations.isEmpty, "\(violations)")
        }
    }

    // Every property the schema names, at each level, is one the full sample encodes somewhere, and the reverse.
    @Test func namesWhatTheReportEncodes() throws {
        let schema = try Self.object(try JSONEncoder().encode(try Self.file().schema))
        let report = try Self.object(try TeamMacReportSamples.full.encoded())
        func compare(_ node: [String: Any], _ value: [String: Any], _ path: String) {
            let properties = node["properties"] as? [String: Any] ?? [:]
            #expect(Set(properties.keys) == Set(value.keys), "\(path)")
            for (name, member) in value {
                guard var described = properties[name] as? [String: Any] else { continue }
                if let items = described["items"] as? [String: Any] {
                    described = items
                }
                if let nested = member as? [String: Any] {
                    compare(described, nested, "\(path).\(name)")
                } else if let list = member as? [[String: Any]], !list.isEmpty {
                    compare(described, Self.merged(list), "\(path).\(name)[]")
                }
            }
        }
        compare(schema, report, "$")
    }

    // The objects of a list as one, each nested object merged too.
    static func merged(_ list: [[String: Any]]) -> [String: Any] {
        var all: [String: Any] = [:]
        for item in list {
            for (key, value) in item {
                if let nested = value as? [String: Any] {
                    all[key] = merged([all[key] as? [String: Any] ?? [:], nested])
                } else {
                    all[key] = value
                }
            }
        }
        return all
    }

    @Test func aGuestsWordsMeetNoString() throws {
        let validator = try SchemaValidator(try Self.file().schema)
        let encoded = try Self.object(try TeamMacReportSamples.full.encoded())
        let planted: [(String, (inout [String: Any]) -> Void)] = [
            ("version", { report in Self.setMachine(&report) { $0["version"] = "Ubuntu 26.04 LTS on jane-mbp" } }),
            ("catalog_image", { report in Self.setMachine(&report, 1) { $0["catalog_image"] = "/Users/jane/x.img" } }),
            (
                "repository",
                { report in
                    Self.setMachine(&report, 2) { machine in
                        var image = machine["image"] as? [String: Any] ?? [:]
                        image["repository"] = "files.example/Jane Secret"
                        machine["image"] = image
                    }
                }
            ),
            ("id", { report in Self.setMachine(&report) { $0["id"] = "jane-build-box" } }),
            ("model", { report in report["model"] = "Jane's MacBook Pro" }),
            ("macos", { report in report["macos"] = "27.0.1 jane" }),
            ("library_free_gb", { report in report["library_free_gb"] = 185 }),
            ("name", { report in report["name"] = "Jane's MacBook Pro" }),
        ]
        for (name, plant) in planted {
            var report = encoded
            plant(&report)
            let data = try JSONSerialization.data(withJSONObject: report)
            #expect(!(try validator.violations(of: data, mode: .strict)).isEmpty, "\(name)")
        }
    }

    static func setMachine(_ report: inout [String: Any], _ index: Int = 0, _ change: (inout [String: Any]) -> Void) {
        var machines = report["machines"] as? [[String: Any]] ?? []
        change(&machines[index])
        report["machines"] = machines
    }
}
