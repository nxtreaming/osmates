import Foundation
import Testing

// `make test` and Xcode's unit test plan skip the screenshot suites, which `make test-render` draws: the suites in
// Screenshots/, the Makefile's pattern and the plan's skipped suites agree (ADR-0047 point 2).
@Suite struct ScreenshotSuitesTests {
    static let target = URL(filePath: #filePath).deletingLastPathComponent()
    static let repository = target.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    struct Plan: Decodable {
        struct Entry: Decodable {
            struct Target: Decodable {
                let name: String
            }

            struct Skipped: Decodable {
                struct Suite: Decodable {
                    let name: String
                }

                let suites: [Suite]
            }

            let target: Target
            let skippedTests: Skipped?
        }

        let testTargets: [Entry]
    }

    // The types each Swift file of the target declares at its top level, by the file's path in the target.
    static func declarations() throws -> [String: [String]] {
        let files = try #require(FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil))
        var declared: [String: [String]] = [:]
        for case let file as URL in files where file.pathExtension == "swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            let path = String(file.standardizedFileURL.path.dropFirst(target.standardizedFileURL.path.count + 1))
            declared[path] = lines.filter { !$0.hasPrefix(" ") && !$0.hasPrefix("//") }.compactMap { line in
                line.firstMatch(of: /\b(?:struct|class|enum|actor)\s+(\w+)/).map { String($0.1) }
            }
        }
        return declared
    }

    static func suites() throws -> Set<String> {
        let drawn = try declarations().filter { $0.key.hasPrefix("Screenshots/") }.values.joined()
        return Set(drawn.filter { $0.hasSuffix("Screenshots") })
    }

    @Test func eachFileInScreenshotsHoldsTheSuiteItIsNamedFor() throws {
        let declared = try Self.declarations()
        #expect(declared.keys.contains { $0.hasPrefix("Screenshots/") })
        for (path, types) in declared {
            if path.hasPrefix("Screenshots/") {
                let name = URL(filePath: path).deletingPathExtension().lastPathComponent
                #expect(name.hasSuffix("Screenshots") && types.contains(name), "\(path)")
            } else {
                #expect(!types.contains { $0.hasSuffix("Screenshots") }, "\(path): make test would skip \(types)")
            }
        }
    }

    @Test func theMakefilesPatternMatchesTheSuitesAlone() throws {
        let makefile = try String(contentsOf: Self.repository.appending(path: "Makefile"), encoding: .utf8)
        let assignment = "SCREENSHOT_SUITES := "
        let line = try #require(makefile.split(separator: "\n").first { $0.hasPrefix(assignment) })
        let pattern = try Regex(String(line.dropFirst(assignment.count)))
        let suites = try Self.suites()
        for type in try Self.declarations().values.joined() {
            let id = "OSMatesInterfaceTests.\(type)/test()"
            #expect((id.firstMatch(of: pattern) != nil) == suites.contains(type), "\(id)")
        }
        #expect("OSMatesTestingTests.ScreenshotsTests/test()".firstMatch(of: pattern) == nil)
    }

    @Test func theUnitTestPlanSkipsTheSuites() throws {
        let data = try Data(contentsOf: Self.repository.appending(path: "UnitTests.xctestplan"))
        let plan = try JSONDecoder().decode(Plan.self, from: data)
        let interface = try #require(plan.testTargets.first { $0.target.name == "OSMatesInterfaceTests" })
        #expect(Set(interface.skippedTests?.suites.map(\.name) ?? []) == (try Self.suites()))
    }
}
