import Foundation
import Testing

// `osmates vm disc` as the built command line parses it: cli.json is what its parser prints, and CI fails a build whose
// parser prints another. Insert and eject, the machine and the image as arguments, --drive 1 unless given and --force
// off unless given (ADR-0152 point 10).
@Suite(.timeLimit(.minutes(1))) struct DiscCommandReferenceTests {
    static func disc() throws -> [String: Any] {
        let reference = try #require(try ReferenceTests.json("docs/reference/cli.json") as? [String: Any])
        func subcommand(_ name: String, of command: [String: Any]?) -> [String: Any]? {
            (command?["subcommands"] as? [[String: Any]])?.first { $0["commandName"] as? String == name }
        }
        return try #require(subcommand("disc", of: subcommand("vm", of: reference["command"] as? [String: Any])))
    }

    static func arguments(of command: String) throws -> [[String: Any]] {
        let subcommands = try #require(try disc()["subcommands"] as? [[String: Any]])
        let found = try #require(subcommands.first { $0["commandName"] as? String == command }, "vm disc \(command)")
        return found["arguments"] as? [[String: Any]] ?? []
    }

    static func names(of argument: [String: Any]) -> [String] {
        (argument["names"] as? [[String: Any]] ?? []).compactMap { name in
            (name["name"] as? String).map { (name["kind"] as? String == "short" ? "-" : "--") + $0 }
        }
    }

    @Test func insertAndEjectAreItsCommands() throws {
        let subcommands = try Self.disc()["subcommands"] as? [[String: Any]] ?? []
        #expect(subcommands.compactMap { $0["commandName"] as? String } == ["insert", "eject"])
        #expect(try Self.disc()["defaultSubcommand"] == nil)
    }

    @Test(arguments: [("insert", ["machine", "image"]), ("eject", ["machine"])])
    func takesTheDriveAndForce(_ command: String, _ positionals: [String]) throws {
        let arguments = try Self.arguments(of: command)
        let named = arguments.filter { $0["kind"] as? String != "positional" }

        #expect(
            arguments.filter { $0["kind"] as? String == "positional" }.compactMap { $0["valueName"] as? String }
                == positionals)
        #expect(named.map(Self.names(of:)) == [["--drive"], ["--force"]])
        let drive = try #require(named.first)
        #expect(drive["kind"] as? String == "option" && drive["defaultValue"] as? String == "1")
        // A flag with no --no-force and no default is false until it is given.
        let force = try #require(named.last)
        #expect(force["kind"] as? String == "flag" && force["defaultValue"] == nil)
    }

    @Test(arguments: [
        "osmates vm disc insert dev x.iso", "osmates vm disc insert dev x.iso --drive 2 --force",
        "osmates vm disc insert --force dev --drive=2 x.iso", "osmates vm disc eject dev",
        "osmates vm disc eject dev --drive 2 --force",
    ])
    func takes(_ line: String) throws {
        let words = try #require(ReferenceTests.words(line))
        #expect(ReferenceTests.problem(with: words, in: try ReferenceTests.cli()) == nil)
    }

    @Test(arguments: [
        "osmates vm disc eject dev x.iso", "osmates vm disc insert dev x.iso y.iso",
        "osmates vm disc insert dev x.iso --json", "osmates vm disc eject dev --all", "osmates vm disc load dev x.iso",
    ])
    func refuses(_ line: String) throws {
        let words = try #require(ReferenceTests.words(line))
        #expect(ReferenceTests.problem(with: words, in: try ReferenceTests.cli()) != nil)
    }
}
