import Foundation
import OSMatesDomain

public struct ServerCommand: Hashable, Sendable {
    public static let entryName = "osmates"

    public var path: String
    public var arguments: [String]
    // The server's name in the client's configuration.
    public var name: String

    public init(path: String, arguments: [String], name: String = ServerCommand.entryName) {
        self.path = path
        self.arguments = arguments
        self.name = name
    }

    // The entry the command line and the app write: `osmates mcp`, with the profile unless it is Full.
    public static func osmates(path: String, profile: AgentProfile) -> ServerCommand {
        ServerCommand(path: path, arguments: profile == .full ? ["mcp"] : ["mcp", "--profile", profile.rawValue])
    }

    // `osmates mcp --mac <Mac>` beside the local server, under a name of its own (ADR-0036 point 11, ADR-0151).
    public static func osmates(path: String, profile: AgentProfile, mac: String) -> ServerCommand {
        ServerCommand(
            path: path,
            arguments: ["mcp", "--mac", mac] + (profile == .full ? [] : ["--profile", profile.rawValue]),
            name: entryName(mac: mac))
    }

    // `osmates-` and the Mac's name or id in lowercase ASCII letters, digits and hyphens. Names can meet here; ids
    // can't, so a name another Mac's entry has goes to the Mac given by its id.
    public static func entryName(mac: String) -> String {
        var slug = ""
        for scalar in mac.lowercased().unicodeScalars {
            if scalar.isASCII, scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) {
                slug.unicodeScalars.append(scalar)
            } else if !slug.hasSuffix("-") {
                slug += "-"
            }
        }
        let trimmed = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return entryName + "-" + (trimmed.isEmpty ? "mac" : String(trimmed.prefix(40)))
    }

    // The Mac of an `osmates mcp --mac` entry.
    public var mac: String? {
        guard arguments.first == "mcp", let flag = arguments.firstIndex(of: "--mac"), flag + 1 < arguments.count
        else { return nil }
        return arguments[flag + 1]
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
    // The bundle identifiers of the Mac app that is the client, whose icon the app shows; empty for a command.
    public let applications: [String]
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
        ([ShellWords.quoted(path), "mcp", "install", id]
            + (profile == .full ? [] : ["--profile", profile.rawValue])).joined(separator: " ")
    }

    init(
        id: String, name: String, nextStep: NextStep, files: [ConfigurationFile], locatedBy: [String] = [],
        applications: [String] = [], aliases: [String] = [], markers: [URL]? = nil, caches: [URL] = [],
        registersThroughClaude: Bool = false
    ) {
        self.id = id
        self.name = name
        self.nextStep = nextStep
        self.locatedBy = locatedBy
        self.applications = applications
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
        case yaml
    }

    let url: URL
    let format: Format
    let path: [String]
    let shape: EntryShape
    // The mode of the file's own folder when the write makes it.
    let directoryMode: Int?
    // The folder of the Hermes profile the file is in, when Hermes would refuse to start in it.
    let missingProfile: URL?

    // The entry of a server named otherwise than `osmates`, in the same place.
    func path(named name: String) -> [String] {
        Array(path.dropLast()) + [name]
    }

    static func json(_ url: URL, at parent: String..., shape: EntryShape = .plain) -> ConfigurationFile {
        ConfigurationFile(
            url: url, format: .json, path: parent + ["osmates"], shape: shape, directoryMode: nil, missingProfile: nil)
    }

    static func toml(_ url: URL) -> ConfigurationFile {
        ConfigurationFile(
            url: url, format: .toml, path: ["mcp_servers", "osmates"], shape: .plain, directoryMode: nil,
            missingProfile: nil)
    }

    // Hermes Agent makes its home 0700.
    static func yaml(_ url: URL, missingProfile: URL?) -> ConfigurationFile {
        ConfigurationFile(
            url: url, format: .yaml, path: ["mcp_servers", "osmates"], shape: .hermes, directoryMode: 0o700,
            missingProfile: missingProfile)
    }

    func document(_ text: String) -> any ConfigurationDocument {
        switch format {
        case .json: JSONCDocument(text)
        case .toml: TOMLDocument(text)
        case .yaml: YAMLDocument(text)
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
    case hermes

    // An install sets only the entry's own values and keeps the person's other members of it.
    var keepsOtherMembers: Bool {
        self == .hermes
    }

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
        // Elicitation off: Hermes declines every URL question, which would end each call that waits for the person.
        case .hermes:
            .object([
                ("command", path), ("args", arguments), ("enabled", .bool(true)),
                ("elicitation", .object([("enabled", .bool(false))])),
            ])
        }
    }

    // Hermes reads `enabled` as tools/mcp_tool_common.py `mcp_server_enabled` does.
    func isTurnedOff(_ entry: ConfigValue) -> Bool {
        switch self {
        case .hermes:
            switch entry["enabled"] {
            case .bool(let enabled)?: !enabled
            case .number(let enabled)?: enabled == 0
            case .string(let enabled)?:
                ["false", "0", "no", "off"].contains(
                    enabled.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            default: false
            }
        case .cline: entry["disabled"] == .bool(true)
        default: false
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
                files: [.json(support.appending(path: "Claude/claude_desktop_config.json"), at: "mcpServers")],
                applications: ["com.anthropic.claudefordesktop"]),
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
                files: [.json(home.appending(path: ".cursor/mcp.json"), at: "mcpServers", shape: .stdio)],
                applications: ["com.todesktop.230313mzl4w4u92"]),
            MCPClient(
                id: "vscode", name: "VS Code",
                nextStep: .reloadThenStart,
                files: [.json(support.appending(path: "Code/User/mcp.json"), at: "servers", shape: .stdio)],
                applications: ["com.microsoft.VSCode"]),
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
                files: [.json(home.appending(path: ".config/zed/settings.json"), at: "context_servers", shape: .zed)],
                applications: ["dev.zed.Zed", "dev.zed.Zed-Preview"]),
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
                applications: ["com.apple.dt.Xcode"], markers: [xcode]),
            MCPClient(
                id: "hermes", name: "Hermes Agent", nextStep: .newSession,
                files: [hermesConfiguration(home: home, environment: environment)],
                locatedBy: ["HERMES_HOME", "HERMES_DATA_DIR_SUFFIX"]),
        ]
    }

    // The file a bare `hermes` reads, as hermes_cli/main.py `_apply_profile_override` finds it.
    private static func hermesConfiguration(home: URL, environment: [String: String]) -> ConfigurationFile {
        let native = home.appending(path: ".hermes" + (environment["HERMES_DATA_DIR_SUFFIX"] ?? ""))
        let variable = (environment["HERMES_HOME"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hermesHome = variable.isEmpty ? nil : URL(filePath: expandingHermesHome(variable, home, environment))
        let root = hermesHome.map { hermesRoot(of: $0, native: native) } ?? native
        let profiles = (hermesHome ?? native).appending(path: "profiles")
        let folder =
            if let hermesHome, hermesHome.deletingLastPathComponent().lastPathComponent == "profiles" {
                hermesHome
            } else if let name = activeProfile(in: root), name != "default", isLiveProfile(name, in: profiles) {
                profiles.appending(path: name)
            } else {
                hermesHome ?? native
            }
        return .yaml(folder.appending(path: "config.yaml"), missingProfile: missingProfile(folder, root: root))
    }

    // hermes_constants.py `_hermes_root_of`.
    private static func hermesRoot(of hermesHome: URL, native: URL) -> URL {
        if resolved(hermesHome).starts(with: resolved(native)) { return native }
        let parent = hermesHome.deletingLastPathComponent()
        return parent.lastPathComponent == "profiles" ? parent.deletingLastPathComponent() : hermesHome
    }

    // What hermes_constants.py `assert_named_profile_home_live` refuses.
    private static func missingProfile(_ folder: URL, root: URL) -> URL? {
        guard let profile = namedProfile(holding: folder, root: root) else { return nil }
        let tombstone = profile.deletingLastPathComponent().appending(path: ".deleted/" + profile.lastPathComponent)
        let manager = FileManager.default
        return manager.fileExists(atPath: tombstone.path) || !manager.fileExists(atPath: profile.path) ? profile : nil
    }

    // hermes_constants.py `named_profile_home`: the `<root>/profiles/<name>` that is or holds the folder.
    private static func namedProfile(holding folder: URL, root: URL) -> URL? {
        var candidate = folder.standardizedFileURL
        while candidate.pathComponents.count > 1 {
            let profiles = candidate.deletingLastPathComponent()
            if profiles.lastPathComponent == "profiles", !candidate.lastPathComponent.hasPrefix("."),
                isHermesProfiles(profiles, root: root)
            {
                return candidate
            }
            if candidate.lastPathComponent == ".hermes" { return nil }
            candidate.deleteLastPathComponent()
        }
        return nil
    }

    // hermes_constants.py `_is_hermes_profiles_root`.
    private static func isHermesProfiles(_ profiles: URL, root: URL) -> Bool {
        let parent = profiles.deletingLastPathComponent()
        if parent.lastPathComponent == ".hermes" { return true }
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: profiles.appending(path: ".deleted").path, isDirectory: &isFolder),
            isFolder.boolValue
        {
            return true
        }
        if ["config.yaml", ".env", "state.db"].contains(where: {
            FileManager.default.fileExists(atPath: parent.appending(path: $0).path)
        }) {
            return true
        }
        return resolved(parent) == resolved(root)
    }

    // `$NAME` and `${NAME}` from the environment, left as written when unset, then a leading `~`.
    private static func expandingHermesHome(_ value: String, _ home: URL, _ environment: [String: String]) -> String {
        let expanded = value.replacing(/\$(?:([A-Za-z0-9_]+)|\{([^}]*)\})/) { match in
            environment[String(match.output.1 ?? match.output.2 ?? "")] ?? String(match.output.0)
        }
        guard expanded == "~" || expanded.hasPrefix("~/") else { return expanded }
        let base = home.path(percentEncoded: false)
        return (base.hasSuffix("/") ? String(base.dropLast()) : base) + expanded.dropFirst()
    }

    // The name `hermes profile use` keeps, read as Hermes reads it, when it can name a profile.
    private static func activeProfile(in root: URL) -> String? {
        guard let data = try? Data(contentsOf: root.appending(path: "active_profile")),
            let text = String(validating: data, as: UTF8.self)
        else { return nil }
        let name = text.trimmingPrefix("\u{FEFF}").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name.wholeMatch(of: /[a-z0-9][a-z0-9_-]{0,63}/) == nil ? nil : name
    }

    // A folder that holds a file Hermes marks a profile with, and that no tombstone in `profiles/.deleted` names.
    private static func isLiveProfile(_ name: String, in profiles: URL) -> Bool {
        let folder = profiles.appending(path: name)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
            !FileManager.default.fileExists(atPath: profiles.appending(path: ".deleted").appending(path: name).path)
        else { return false }
        return ["config.yaml", ".env", "SOUL.md", "profile.yaml", "auth.json", "state.db"].contains { marker in
            let attributes = try? FileManager.default.attributesOfItem(atPath: folder.appending(path: marker).path)
            let type = attributes?[.type] as? FileAttributeType
            return type == .typeRegular || type == .typeSymbolicLink
        }
    }

    // The path with the links of its existing part resolved, as Python's `Path.resolve()`.
    private static func resolved(_ url: URL) -> [String] {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while existing.pathComponents.count > 1 {
            if let real = realpath(existing.path(percentEncoded: false), nil) {
                defer { free(real) }
                return URL(filePath: String(cString: real)).pathComponents + rest
            }
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return url.standardizedFileURL.pathComponents
    }
}
