import Foundation

// What docs/reference names of OSMates' own, which `make docs-reference` writes from the build (ADR-0092): the command
// line's subcommands and long options, and MCP's tools with their arguments. An explanation's words name none of them
// (ADR-0104).
public struct ReferenceVocabulary: Sendable {
    public var subcommands: Set<String> = []
    public var longOptions: Set<String> = []
    public var tools: Set<String> = []
    public var arguments: [String: Set<String>] = [:]

    // What api.json says of a command with --json (ADR-0130): paths are under docs/reference.
    public struct JSONCommand: Sendable {
        public var lines: Bool
        public var output: String
        public var alternative: (flag: String, output: String)?
        // It prints its result before it fails a check.
        public var checks: Bool
    }

    public var reference: URL
    // Each command's subcommands by name, and the one it runs when given none, keyed by its path.
    public var commands: [[String]: Set<String>] = [:]
    public var defaultSubcommands: [[String]: String] = [:]
    public var jsonCommands: [[String]: JSONCommand] = [:]
    public var cliError: String?
    // `osmates agent`'s commands and the tool each runs, `<tool>` for `call`, which fail with MCP's error object; each
    // tool's output schema (ADR-0143).
    public var toolCommands: [[String]: String] = [:]
    public var toolOutputs: [String: String] = [:]
    public var mcpError: String?

    // The repository that holds docs/reference, from a test file's #filePath under Packages/OSMatesKit/Tests.
    public static func repository(of testFile: String) -> URL {
        var url = URL(filePath: testFile)
        for _ in 0..<5 {
            url.deleteLastPathComponent()
        }
        return url
    }

    public init(repository: URL) throws {
        let reference = repository.appending(path: "docs/reference")
        self.reference = reference
        let cli = try JSONSerialization.jsonObject(with: Data(contentsOf: reference.appending(path: "cli.json")))
        if let command = (cli as? [String: Any])?["command"] as? [String: Any] {
            collect(command)
            collect(path: [], command)
        }
        let api = try JSONSerialization.jsonObject(with: Data(contentsOf: reference.appending(path: "api.json")))
        let commandLine = (api as? [String: Any])?["cli"] as? [String: Any]
        cliError = commandLine?["error"] as? String
        let mcpSection = (api as? [String: Any])?["mcp"] as? [String: Any]
        mcpError = mcpSection?["error"] as? String
        for tool in mcpSection?["tools"] as? [[String: Any]] ?? [] {
            if let name = tool["name"] as? String, let output = tool["output"] as? String {
                toolOutputs[name] = output
            }
        }
        for entry in commandLine?["commands"] as? [[String: Any]] ?? [] {
            if let command = entry["command"] as? String, let tool = entry["tool"] as? String {
                toolCommands[command.split(separator: " ").map(String.init)] = tool
            }
            guard let command = entry["command"] as? String, let output = entry["output"] as? String else { continue }
            let alternative = (entry["alternative"] as? [String: Any]).flatMap { alternative in
                (alternative["flag"] as? String).flatMap { flag in
                    (alternative["output"] as? String).map { (flag: flag, output: $0) }
                }
            }
            jsonCommands[command.split(separator: " ").map(String.init)] = JSONCommand(
                lines: entry["form"] as? String == "lines", output: output, alternative: alternative,
                checks: (entry["exitStatuses"] as? [String] ?? []).contains("checkFailed"))
        }
        let mcp = try JSONSerialization.jsonObject(with: Data(contentsOf: reference.appending(path: "mcp.json")))
        for tool in (mcp as? [String: Any])?["tools"] as? [[String: Any]] ?? [] {
            guard let name = tool["name"] as? String else { continue }
            tools.insert(name)
            let schema = tool["inputSchema"] as? [String: Any]
            arguments[name] = Set(((schema?["properties"] as? [String: Any]) ?? [:]).keys)
        }
    }

    private mutating func collect(path: [String], _ command: [String: Any]) {
        if let name = command["defaultSubcommand"] as? String {
            defaultSubcommands[path] = name
        }
        var names: Set<String> = []
        for subcommand in command["subcommands"] as? [[String: Any]] ?? [] {
            guard let name = subcommand["commandName"] as? String else { continue }
            names.insert(name)
            collect(path: path + [name], subcommand)
        }
        commands[path] = names
    }

    // The command an argv runs, below `osmates`: its words while they name subcommands, options skipped, then the
    // default subcommands, so `audit --json` is audit show.
    public func command(of argv: [String]) -> [String] {
        var path: [String] = []
        for word in argv.prefix(while: { $0 != "--" }) {
            if word.hasPrefix("-") { continue }
            guard commands[path]?.contains(word) == true else { break }
            path.append(word)
        }
        while let next = defaultSubcommands[path] {
            path.append(next)
        }
        return path
    }

    // A schema file api.json names.
    public func schema(at path: String) throws -> SchemaValidator {
        try SchemaValidator(file: reference.appending(path: path))
    }

    private mutating func collect(_ command: [String: Any]) {
        for argument in command["arguments"] as? [[String: Any]] ?? [] {
            for name in argument["names"] as? [[String: Any]] ?? [] where name["kind"] as? String == "long" {
                if let text = name["name"] as? String, !["help", "version"].contains(text) {
                    longOptions.insert("--" + text)
                }
            }
        }
        for subcommand in command["subcommands"] as? [[String: Any]] ?? [] {
            if let name = subcommand["commandName"] as? String {
                subcommands.insert(name)
            }
            collect(subcommand)
        }
    }

    // Commands of the Mac and the guest, and osmatesd's unpacker child's arguments, which are content and stay in the
    // words; each names an option OSMates has too.
    public static let hostCommands = [
        "log show --last", "diskutil image create from --format", "--format=gnu", "diff --git", "display --scale",
        "xcode-select --install", "--format takes raw", "busctl --user set-property", "is-active --quiet",
        "cloud-init status --wait", "clearpart --all", "is-system-running --wait", "sshkey --username", "repo --name",
        "systemctl --user list-units",
    ]

    // A backtick, `osmates <subcommand>`, a tool or an argument with an underscore, and a long option of OSMates'.
    public func ownWords(in text: String) -> [String] {
        // Every host command holds "--", so a text without any of these marks holds none of the words below.
        guard text.contains("`") || text.contains("osmates ") || text.contains("_") || text.contains("--") else {
            return []
        }
        var text = text
        for command in Self.hostCommands {
            text = text.replacing(command, with: "")
        }
        var found: [String] = []
        if text.contains("`") {
            found.append("`")
        }
        for match in text.matches(of: /osmates ([a-z][a-z-]*)/) where subcommands.contains(String(match.1)) {
            found.append(String(match.0))
        }
        var argumentNames: Set<String>?
        for match in text.matches(of: /[a-z]+_[a-z_]+/) {
            let word = String(match.0)
            let names = argumentNames ?? arguments.values.reduce(into: Set<String>()) { $0.formUnion($1) }
            argumentNames = names
            if tools.contains(word) || names.contains(word) {
                found.append(word)
            }
        }
        for match in text.matches(of: /--[a-z][a-z-]*/) where longOptions.contains(String(match.0)) {
            found.append(String(match.0))
        }
        return found
    }
}
