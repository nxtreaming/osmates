import Foundation
import Testing

// `osmates vm update-firmware` as the built command line parses it: the machine, --without-agent off unless given, and
// --json (ADR-0172).
@Suite(.timeLimit(.minutes(1))) struct UpdateFirmwareCommandReferenceTests {
    static func command() throws -> [String: Any] {
        let reference = try #require(try ReferenceTests.json("docs/reference/cli.json") as? [String: Any])
        func subcommand(_ name: String, of command: [String: Any]?) -> [String: Any]? {
            (command?["subcommands"] as? [[String: Any]])?.first { $0["commandName"] as? String == name }
        }
        return try #require(
            subcommand("update-firmware", of: subcommand("vm", of: reference["command"] as? [String: Any])))
    }

    @Test func takesTheMachineAndWithoutAgent() throws {
        let arguments = try Self.command()["arguments"] as? [[String: Any]] ?? []
        #expect(
            arguments.filter { $0["kind"] as? String == "positional" }.compactMap { $0["valueName"] as? String }
                == ["machine"])
        let withoutAgent = try #require(
            arguments.first { argument in
                (argument["names"] as? [[String: Any]] ?? []).contains { $0["name"] as? String == "without-agent" }
            })
        #expect(withoutAgent["kind"] as? String == "flag" && withoutAgent["defaultValue"] == nil)
    }

    @Test(arguments: [
        "osmates vm update-firmware win", "osmates vm update-firmware win --without-agent",
        "osmates vm update-firmware win --json",
    ])
    func takes(_ line: String) throws {
        let words = try #require(ReferenceTests.words(line))
        #expect(ReferenceTests.problem(with: words, in: try ReferenceTests.cli()) == nil)
    }
}
