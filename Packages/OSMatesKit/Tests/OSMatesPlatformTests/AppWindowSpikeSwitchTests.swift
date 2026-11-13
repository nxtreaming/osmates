import Foundation
import Testing

// `DebugOnlySwitchTests.releaseBuildsDefineNoDebug` holds that a Release build defines no DEBUG (ADR-0202 point 1).
@Suite struct AppWindowSpikeSwitchTests {
    static let names = ["AppWindowSpike", "SpikeAgent", "SpikeAppWindow", "spikeAppWindow", "startSpike", "spikeAgent"]

    @Test func theSpikeIsInDebugBuildsAlone() throws {
        let pattern = try Regex("\\b(" + Self.names.joined(separator: "|") + ")\\b")
        var found = 0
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
                    #expect(entry.debugOnly, "\(file.path):\(entry.number) is in Release builds: \(entry.line)")
                }
            }
        }
        #expect(found >= 8, "the scan found the spike")
    }
}
