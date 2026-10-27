import Foundation
import OSMatesDomain
import Testing

// docs/guide/requirements.md says what each template gets and needs at least, as the catalog has it, and every guide
// names the deployment target as the Mac's requirement (ADR-0092).
struct RequirementsDocumentTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func read(_ path: String) throws -> String {
        try String(contentsOf: repository.appending(path: path), encoding: .utf8)
    }

    // The CLI's ByteCount rule: the largest unit that divides the size exactly.
    static func size(_ bytes: UInt64) -> String {
        for (unit, scale) in [("TiB", UInt64(1) << 40), ("GiB", 1 << 30), ("MiB", 1 << 20), ("KiB", 1 << 10)]
        where bytes >= scale && bytes % scale == 0 {
            return "\(bytes / scale) \(unit)"
        }
        return "\(bytes) bytes"
    }

    static func describe(_ resources: MachineResources) -> String {
        let cpus = resources.cpuCount == 1 ? "1 CPU" : "\(resources.cpuCount) CPUs"
        return "\(cpus), \(size(resources.memorySize)) memory, \(size(resources.diskSize)) disk"
    }

    @Test func listsEveryTemplatesDefaultsAndMinimums() throws {
        let document = try Self.read("docs/guide/requirements.md")
        let rows = document.components(separatedBy: "\n").filter { $0.hasPrefix("| ") }

        for template in MachineTemplate.catalog() {
            let row =
                "| \(template.title) | \(Self.describe(template.defaults)) | \(Self.describe(template.minimums)) |"
            #expect(rows.contains(row), "requirements.md has no row \(row)")
        }
        #expect(rows.count == MachineTemplate.catalog().count + 1, "a row for each template, and the header")
    }

    @Test func namesTheDeploymentTarget() throws {
        let settings = try Self.read("Configs/Shared.xcconfig")
        let target = try #require(
            settings.components(separatedBy: "\n").lazy.compactMap { line in
                line.wholeMatch(of: /MACOSX_DEPLOYMENT_TARGET *= *([0-9.]+)/).map { String($0.1) }
            }.first)
        let version = target.hasSuffix(".0") ? String(target.dropLast(2)) : target

        let folder = Self.repository.appending(path: "docs/guide")
        var named: [String: [String]] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.hasSuffix(".md") {
            let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
            named[name] = text.matches(of: /macOS ([0-9.]+) or later on a Mac with Apple silicon/).map { String($0.1) }
        }

        #expect(named["requirements.md"]?.isEmpty == false, "requirements.md names no macOS version")
        for (name, versions) in named.sorted(by: { $0.key < $1.key }) {
            for stated in versions {
                #expect(stated == version, "\(name) says macOS \(stated), not \(version)")
            }
        }
    }
}
