import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import Testing

// The release soak's displays phase on its own, without the night (ADR-0245): a clone of each stopped machine that
// OSMATES_DISPLAY_SIZES_MACHINES names, comma-separated, one at a time, each deleted after. A Debug build with
// OSMATES_DISPLAY_SIZES_WINDOW_SCALE=1 sets each clone's TestWindowScale, which the check must fail on.
extension IntegrationTests {
    @Suite(
        .serialized,
        .enabled(if: DisplaySizesTests.sources != nil, "Set OSMATES_DISPLAY_SIZES_MACHINES to the machines to clone."))
    struct DisplaySizes {
        let environment = IntegrationEnvironment.current

        @Test(.timeLimit(.minutes(120))) func checksEachMachinesDisplayByNumbers() async throws {
            let environment = try #require(environment)
            let sources = try #require(DisplaySizesTests.sources)
            let windowScale = IntegrationEnvironment.setting("OSMATES_DISPLAY_SIZES_WINDOW_SCALE").flatMap { Int($0) }
            try #require(try environment.runningMachines().isEmpty, "no machine running, for one guest at a time")
            let run = DisplaySizesRun(environment: environment)
            let id = UUID().uuidString.prefix(6).lowercased()
            defer { environment.deleteDefault(DisplaySizesRun.worker, DisplaySizesRun.windowScaleKey) }
            for source in sources {
                let details = try #require(
                    try environment.info(of: source).configuration, "\(source) is no library machine")
                let machine = try #require(
                    DisplaySizeCheck.Machine(engine: details.engine, system: details.operatingSystem),
                    "\(source) is no Windows on the engine and no Linux")
                let clone = "it-display-\(id)-\(machine.rawValue)"
                try environment.run(environment.cli, "vm", "clone", source, clone, timeout: .seconds(600))
                defer { environment.remove(clone) }
                if let windowScale {
                    try run.feignsTheWindowScale(windowScale, of: clone)
                }
                await run.checks(machine, named: clone, restoring: false)
            }
            let report = try DisplaySizesTests.encoder.encode(run.pairs)
            Attachment.record(report, named: "display-sizes-\(id).json")
            for note in run.notes {
                print("Display sizes: \(note)")
            }
            for finding in run.findings {
                Issue.record(Comment(rawValue: finding.description))
            }
        }
    }
}

enum DisplaySizesTests {
    static var sources: [String]? {
        IntegrationEnvironment.setting("OSMATES_DISPLAY_SIZES_MACHINES").map {
            $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }.flatMap { $0.isEmpty ? nil : $0 }
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
