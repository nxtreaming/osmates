import Foundation
import OSMatesDomain

public struct ServerCommand: Hashable, Sendable {
    public var path: String
    public var arguments: [String]

    public init(path: String, arguments: [String]) {
        self.path = path
        self.arguments = arguments
    }

    // The entry the command line and the app write: `osmates mcp`, with the profile unless it is Full.
    public static func osmates(path: String, profile: AgentProfile) -> ServerCommand {
        ServerCommand(path: path, arguments: profile == .full ? ["mcp"] : ["mcp", "--profile", profile.rawValue])
    }

    public var profile: AgentProfile? {
        if arguments == ["mcp"] { return .full }
        guard arguments.count == 3, arguments[0] == "mcp", arguments[1] == "--profile" else { return nil }
        return AgentProfile(rawValue: arguments[2])
    }
}

public struct MCPClient: Hashable, Sendable, Identifiable {
    // What the person does once the client is registered, which each surface words.
    public enum NextStep: Hashable, Sendable {
        case newSession
        case restart
        // VS Code: reload the window, then start osmates in its list of servers.
        case reloadThenStart
    }

    public let id: String
    public let name: String
    public let nextStep: NextStep
    // The environment variables that can move the client's files, which an app opened from the Finder does not have.
    public let locatedBy: [String]
    let files: [ConfigurationFile]
    let aliases: [String]
    let markers: [URL]
    let caches: [URL]
    let registersThroughClaude: Bool

    public var configurationFiles: [URL] {
        files.map(\.url)
    }

    // What registers it from Terminal, with this osmates.
    public func installCommand(osmates path: String, profile: AgentProfile) -> String {
        ([SSHConfiguration.shellQuoted(path), "mcp", "install", id]
            + (profile == .full ? [] : ["--profile", profile.rawValue])).joined(separator: " ")
    }

    init(
        id: String, name: String, nextStep: NextStep, files: [ConfigurationFile], locatedBy: [String] = [],
        aliases: [String] = [], markers: [URL]? = nil, caches: [URL] = [], registersThroughClaude: Bool = false
    ) {
        self.id = id
        self.name = name
        self.nextStep = nextStep
        self.locatedBy = locatedBy
        self.files = files
        self.aliases = aliases
        self.markers = markers ?? files.prefix(1).map { $0.url.deletingLastPathComponent() }
        self.caches = caches
        self.registersThroughClaude = registersThroughClaude
    }
}

struct ConfigurationFile: Hashable, Sendable {
    enum Format: Hashable, Sendable {
        case json
        case toml
    }

    let url: URL
    let format: Format
    let path: [String]
    let shape: EntryShape

    static func json(_ url: URL, at parent: String..., shape: EntryShape = .plain) -> ConfigurationFile {
        ConfigurationFile(url: url, format: .json, path: parent + ["osmates"], shape: shape)
    }

    static func toml(_ url: URL) -> ConfigurationFile {
        ConfigurationFile(url: url, format: .toml, path: ["mcp_servers", "osmates"], shape: .plain)
    }

    func document(_ text: String) -> any ConfigurationDocument {
        switch format {
        case .json: JSONCDocument(text)
        case .toml: TOMLDocument(text)
        }
    }
}

enum EntryShape: Hashable, Sendable {
    case plain
    case stdio
    case claudeCode
    case zed
    case cline
    case openCode

    func entry(for command: ServerCommand) -> ConfigValue {
        let path = ConfigValue.string(command.path)
        let arguments = ConfigValue.array(command.arguments.map(ConfigValue.string))
        let stdio = ConfigValue.string("stdio")
        return switch self {
        case .plain: .object([("command", path), ("args", arguments)])
        case .stdio: .object([("type", stdio), ("command", path), ("args", arguments)])
        case .claudeCode: .object([("type", stdio), ("command", path), ("args", arguments), ("env", .object([]))])
        case .zed: .object([("command", path), ("args", arguments), ("env", .object([]))])
        case .cline:
            .object([
                ("transport", .object([("type", stdio), ("command", path), ("args", arguments)])),
                ("disabled", .bool(false)),
            ])
        case .openCode:
            .object([
                ("type", .string("local")),
                ("command", .array(([command.path] + command.arguments).map(ConfigValue.string))),
            ])
        }
    }

    func command(in entry: ConfigValue) -> ServerCommand? {
        switch self {
        case .openCode:
            guard let parts = entry["command"]?.strings, let path = parts.first else { return nil }
            return ServerCommand(path: path, arguments: Array(parts.dropFirst()))
        case .cline:
            return EntryShape.plain.command(in: entry["transport"] ?? entry)
        default:
            guard let path = entry["command"]?.string else { return nil }
            return ServerCommand(path: path, arguments: entry["args"]?.strings ?? [])
        }
    }
}

extension MCPClient {
    static func catalog(home: URL, environment: [String: String]) -> [MCPClient] {
        func location(_ variable: String) -> URL? {
            guard let value = environment[variable], !value.isEmpty else { return nil }
            return URL(filePath: value)
        }
        let support = home.appending(path: "Library/Application Support")
        let config = location("XDG_CONFIG_HOME") ?? home.appending(path: ".config")
        let gemini = home.appending(path: ".gemini")
        let xcode = home.appending(path: "Library/Developer/Xcode/CodingAssistant")
        let openCode = config.appending(path: "opencode")
        let openCodeFile = ["opencode.jsonc", "opencode.json"].map { openCode.appending(path: $0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        let clineSettings =
            location("CLINE_DATA_DIR")?.appending(path: "settings")
            ?? (location("CLINE_DIR") ?? home.appending(path: ".cline")).appending(path: "data/settings")
        let cline = location("CLINE_MCP_SETTINGS_PATH") ?? clineSettings.appending(path: "cline_mcp_settings.json")
        let antigravity = ["antigravity", "antigravity-cli", "antigravity-ide"].map { gemini.appending(path: $0) }
        // CLAUDE_CONFIG_DIR holds what ~/.claude holds, and .claude.json.
        let claude = location("CLAUDE_CONFIG_DIR")
        let claudeFile = (claude ?? home).appending(path: ".claude.json")
        return [
            MCPClient(
                id: "claude-code", name: "Claude Code", nextStep: .newSession,
                files: [.json(claudeFile, at: "mcpServers", shape: .claudeCode)], locatedBy: ["CLAUDE_CONFIG_DIR"],
                markers: [claude ?? home.appending(path: ".claude"), claudeFile], registersThroughClaude: true),
            MCPClient(
                id: "claude-desktop", name: "Claude Desktop", nextStep: .restart,
                files: [.json(support.appending(path: "Claude/claude_desktop_config.json"), at: "mcpServers")]),
            MCPClient(
                id: "codex", name: "Codex", nextStep: .newSession,
                files: [
                    .toml((location("CODEX_HOME") ?? home.appending(path: ".codex")).appending(path: "config.toml"))
                ], locatedBy: ["CODEX_HOME"]),
            // ~/.gemini also holds Antigravity's files.
            MCPClient(
                id: "gemini", name: "Gemini CLI", nextStep: .newSession,
                files: [.json(gemini.appending(path: "settings.json"), at: "mcpServers")],
                markers: [gemini.appending(path: "settings.json")]),
            MCPClient(
                id: "antigravity", name: "Antigravity", nextStep: .restart,
                files: [.json(gemini.appending(path: "config/mcp_config.json"), at: "mcpServers")],
                markers: antigravity + [gemini.appending(path: "config")],
                caches: antigravity.map { $0.appending(path: "mcp/osmates") }),
            MCPClient(
                id: "grok", name: "Grok Build", nextStep: .newSession,
                files: [.toml((location("GROK_HOME") ?? home.appending(path: ".grok")).appending(path: "config.toml"))],
                locatedBy: ["GROK_HOME"]),
            MCPClient(
                id: "cursor", name: "Cursor", nextStep: .restart,
                files: [.json(home.appending(path: ".cursor/mcp.json"), at: "mcpServers", shape: .stdio)]),
            MCPClient(
                id: "vscode", name: "VS Code",
                nextStep: .reloadThenStart,
                files: [.json(support.appending(path: "Code/User/mcp.json"), at: "servers", shape: .stdio)]),
            MCPClient(
                id: "devin", name: "Devin", nextStep: .restart,
                files: [.json(config.appending(path: "devin/mcp_config.json"), at: "mcpServers")],
                locatedBy: ["XDG_CONFIG_HOME"], aliases: ["windsurf"]),
            MCPClient(
                id: "cline", name: "Cline", nextStep: .restart,
                files: [.json(cline, at: "mcpServers", shape: .cline)],
                locatedBy: ["CLINE_DATA_DIR", "CLINE_DIR", "CLINE_MCP_SETTINGS_PATH"]),
            // Zed reads ~/.config/zed on macOS whatever XDG_CONFIG_HOME says.
            MCPClient(
                id: "zed", name: "Zed", nextStep: .restart,
                files: [.json(home.appending(path: ".config/zed/settings.json"), at: "context_servers", shape: .zed)]),
            MCPClient(
                id: "opencode", name: "OpenCode", nextStep: .newSession,
                files: [
                    .json(
                        openCodeFile ?? openCode.appending(path: "opencode.json"), at: "mcp", "servers",
                        shape: .openCode)
                ], locatedBy: ["XDG_CONFIG_HOME"]),
            MCPClient(
                id: "xcode", name: "Xcode", nextStep: .restart,
                files: [
                    .json(xcode.appending(path: "ClaudeAgentConfig/.claude.json"), at: "mcpServers", shape: .stdio),
                    .toml(xcode.appending(path: "codex/config.toml")),
                ],
                markers: [xcode]),
        ]
    }
}
