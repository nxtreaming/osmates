import Foundation

// What docs/reference names of OSMates' own, which `make docs-reference` writes from the build (ADR-0092): the command
// line's subcommands and long options, and MCP's tools with their arguments. An explanation's words name none of them
// (ADR-0104).
public struct ReferenceVocabulary: Sendable {
    public var subcommands: Set<String> = []
    public var longOptions: Set<String> = []
    public var tools: Set<String> = []
    public var arguments: [String: Set<String>] = [:]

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
        let cli = try JSONSerialization.jsonObject(with: Data(contentsOf: reference.appending(path: "cli.json")))
        if let command = (cli as? [String: Any])?["command"] as? [String: Any] {
            collect(command)
        }
        let mcp = try JSONSerialization.jsonObject(with: Data(contentsOf: reference.appending(path: "mcp.json")))
        for tool in (mcp as? [String: Any])?["tools"] as? [[String: Any]] ?? [] {
            guard let name = tool["name"] as? String else { continue }
            tools.insert(name)
            let schema = tool["inputSchema"] as? [String: Any]
            arguments[name] = Set(((schema?["properties"] as? [String: Any]) ?? [:]).keys)
        }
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

    // Commands of the Mac and the guest, which are content and stay in the words; each names an option OSMates has too.
    public static let hostCommands = [
        "log show --last", "diskutil image create from --format", "--format=gnu", "diff --git", "display --scale",
        "xcode-select --install",
    ]

    // A backtick, `osmates <subcommand>`, a tool or an argument with an underscore, and a long option of OSMates'.
    public func ownWords(in text: String) -> [String] {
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
        let argumentNames = arguments.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        for match in text.matches(of: /[a-z]+_[a-z_]+/) {
            let word = String(match.0)
            if tools.contains(word) || argumentNames.contains(word) {
                found.append(word)
            }
        }
        for match in text.matches(of: /--[a-z][a-z-]*/) where longOptions.contains(String(match.0)) {
            found.append(String(match.0))
        }
        return found
    }
}
