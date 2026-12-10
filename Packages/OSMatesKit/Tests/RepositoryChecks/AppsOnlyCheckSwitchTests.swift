import Foundation
import Testing

// The guest checks' channel into the apps-only view is in Debug builds alone; `DebugOnlySwitchTests` holds that a
// Release build defines no DEBUG (ADR-0249 point 16).
@Suite struct AppsOnlyCheckSwitchTests {
    // The channel's names, then the hooks the view and its frames give it.
    static let names = [
        "AppsOnlyCheck", "AppsOnlyCheckCommands", "AppsOnlyCheckCommand", "AppsOnlyCheckRefusal", "AppsOnlyCheckPixels",
        "appsOnlyCheck", "appsOnlyCheckFrame", "openForCheck", "runnerForCheck", "keysForCheck",
    ]

    @Test func theChannelIsInDebugBuildsAlone() throws {
        let pattern = try Regex("\\b(" + Self.names.joined(separator: "|") + ")\\b").wordBoundaryKind(.simple)
        var found = 0
        var named: Set<String> = []
        for folder in DebugOnlySwitchTests.folders {
            let root = DebugOnlySwitchTests.repository.appending(path: folder)
            let files =
                FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                guard text.contains(pattern) else { continue }
                for entry in DebugOnlySwitchTests.debugOnlyLines(text) where entry.line.contains(pattern) {
                    found += 1
                    named.formUnion(entry.line.matches(of: pattern).map { String(entry.line[$0.range]) })
                    #expect(entry.debugOnly, "\(file.path):\(entry.number) is in Release builds: \(entry.line)")
                }
            }
        }
        #expect(found >= 10, "the scan found the channel")
        #expect(named == Set(Self.names), "each name is used")
    }

    // release.sh refuses a program that carries the channel's names, as its default's or a type's.
    @Test(arguments: ReleaseReportsTests.programs, ["AppsOnlyCheck", "13AppsOnlyCheckC"])
    func aReleaseThatCarriesTheChannelIsRefused(_ program: String, _ name: String) throws {
        let outcome = try DebugOnlySwitchTests.checkRelease(carrying: [program: " $s13OSMatesWorker" + name])
        #expect(outcome.status == 1 && outcome.error.contains("only a Debug build has"), "\(outcome.error)")
    }
}
