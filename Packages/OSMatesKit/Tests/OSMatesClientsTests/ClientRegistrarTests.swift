import Foundation
import OSMatesClients
import Synchronization
import Testing

@Suite struct ClientRegistrarTests {
    struct Shape: Sendable, CustomTestStringConvertible {
        let client: String
        let file: String
        let keys: [String]
        let entry: String

        var testDescription: String { client }
    }

    static let path = "/Applications/OSMates.app/Contents/Helpers/osmates"
    static let plain = #"{"command": "\#(path)", "args": ["mcp"]}"#
    static let stdio = #"{"type": "stdio", "command": "\#(path)", "args": ["mcp"]}"#
    static let shapes = [
        Shape(
            client: "claude-desktop", file: "Library/Application Support/Claude/claude_desktop_config.json",
            keys: ["mcpServers"], entry: plain),
        Shape(client: "gemini", file: ".gemini/settings.json", keys: ["mcpServers"], entry: plain),
        Shape(client: "antigravity", file: ".gemini/config/mcp_config.json", keys: ["mcpServers"], entry: plain),
        Shape(client: "cursor", file: ".cursor/mcp.json", keys: ["mcpServers"], entry: stdio),
        Shape(
            client: "vscode", file: "Library/Application Support/Code/User/mcp.json", keys: ["servers"], entry: stdio),
        Shape(client: "devin", file: ".config/devin/mcp_config.json", keys: ["mcpServers"], entry: plain),
        Shape(client: "windsurf", file: ".config/devin/mcp_config.json", keys: ["mcpServers"], entry: plain),
        Shape(
            client: "cline", file: ".cline/data/settings/cline_mcp_settings.json", keys: ["mcpServers"],
            entry: #"{"transport": {"type": "stdio", "command": "\#(path)", "args": ["mcp"]}, "disabled": false}"#),
        Shape(
            client: "zed", file: ".config/zed/settings.json", keys: ["context_servers"],
            entry: #"{"command": "\#(path)", "args": ["mcp"], "env": {}}"#),
        Shape(
            client: "opencode", file: ".config/opencode/opencode.json", keys: ["mcp", "servers"],
            entry: #"{"type": "local", "command": ["\#(path)", "mcp"]}"#),
        Shape(
            client: "xcode", file: "Library/Developer/Xcode/CodingAssistant/ClaudeAgentConfig/.claude.json",
            keys: ["mcpServers"], entry: stdio),
    ]
    static let tables = [
        ("codex", ".codex/config.toml"), ("grok", ".grok/config.toml"),
        ("xcode", "Library/Developer/Xcode/CodingAssistant/codex/config.toml"),
    ]

    let home: URL
    let osmates = ServerCommand(path: path, arguments: ["mcp"])

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-clients-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func registrar(
        _ environment: [String: String] = [:], run: @escaping ClientRegistrar.Runner = { _, _ in }
    ) -> ClientRegistrar {
        ClientRegistrar(home: home, environment: environment, run: run)
    }

    func client(_ id: String, _ registrar: ClientRegistrar? = nil) throws -> MCPClient {
        try #require((registrar ?? self.registrar()).client(withID: id))
    }

    func file(_ path: String) -> URL {
        home.appending(path: path)
    }

    func write(_ text: String, to path: String, mode: Int = 0o644) throws {
        let url = file(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: file(path), encoding: .utf8)
    }

    func mode(of path: String) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: file(path).path)[.posixPermissions] as? Int
    }

    func install(_ id: String, _ command: ServerCommand? = nil) throws {
        let registrar = registrar()
        try registrar.apply(registrar.plan(installing: command ?? osmates, in: client(id, registrar)))
    }

    @Test(arguments: shapes)
    func writesEachClientsEntry(_ shape: Shape) throws {
        try install(shape.client)

        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: file(shape.file))) as? NSDictionary
        let entry = shape.keys.reduce(written) { $0?[$1] as? NSDictionary }?["osmates"] as? NSDictionary
        let expected = try JSONSerialization.jsonObject(with: Data(shape.entry.utf8)) as? NSDictionary
        #expect(entry == expected)
        #expect(try mode(of: shape.file) == 0o600)
        let status = try registrar().status(of: client(shape.client))
        #expect(status.registrations.first { $0.file == file(shape.file) }?.command == osmates)
    }

    @Test(arguments: tables)
    func writesEachClientsTable(_ id: String, _ path: String) throws {
        try install(id, ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "read-only"]))

        #expect(
            try read(path) == """
                [mcp_servers.osmates]
                command = "\(Self.path)"
                args = ["mcp", "--profile", "read-only"]

                """)
        let status = try registrar().status(of: client(id))
        #expect(status.registrations.first { $0.file == file(path) }?.command?.arguments.last == "read-only")
    }

    @Test func honoursEnvironmentOverrides() throws {
        func files(_ id: String, _ environment: [String: String]) throws -> [String] {
            try client(id, registrar(environment)).configurationFiles.map(\.path)
        }
        #expect(try files("codex", ["CODEX_HOME": "/c"]) == ["/c/config.toml"])
        #expect(try files("grok", ["GROK_HOME": "/g"]) == ["/g/config.toml"])
        #expect(try files("cline", ["CLINE_MCP_SETTINGS_PATH": "/m.json", "CLINE_DIR": "/d"]) == ["/m.json"])
        #expect(
            try files("cline", ["CLINE_DATA_DIR": "/data", "CLINE_DIR": "/d"]) == [
                "/data/settings/cline_mcp_settings.json"
            ])
        #expect(try files("cline", ["CLINE_DIR": "/d"]) == ["/d/data/settings/cline_mcp_settings.json"])
        #expect(try files("devin", ["XDG_CONFIG_HOME": "/x"]) == ["/x/devin/mcp_config.json"])
        #expect(try files("opencode", ["XDG_CONFIG_HOME": "/x"]) == ["/x/opencode/opencode.json"])
        #expect(try files("zed", ["XDG_CONFIG_HOME": "/x"]) == [file(".config/zed/settings.json").path])
        #expect(try files("codex", ["CODEX_HOME": ""]) == [file(".codex/config.toml").path])
    }

    @Test func prefersAnExistingOpenCodeJSONC() throws {
        try write("{\n  // mine\n}\n", to: ".config/opencode/opencode.jsonc")

        try install("opencode")

        #expect(
            try read(".config/opencode/opencode.jsonc") == """
                {
                  // mine
                  "mcp": {
                    "servers": {
                      "osmates": {
                        "type": "local",
                        "command": ["\(Self.path)", "mcp"]
                      }
                    }
                  }
                }

                """)
        #expect(!FileManager.default.fileExists(atPath: file(".config/opencode/opencode.json").path))
    }

    @Test func backsUpTheFileAndKeepsItsMode() throws {
        let original = "model = \"gpt-5\"\n"
        try write(original, to: ".codex/config.toml", mode: 0o600)

        try install("codex")

        #expect(try read(".codex/config.toml.osmates-backup") == original)
        #expect(try mode(of: ".codex/config.toml.osmates-backup") == 0o600)
        #expect(try mode(of: ".codex/config.toml") == 0o600)
        let installed = try read(".codex/config.toml")
        #expect(installed.hasPrefix(original + "\n[mcp_servers.osmates]\n"))

        try install("codex", ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "operator"]))

        #expect(try read(".codex/config.toml.osmates-backup") == installed)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file(".codex").path)
        #expect(leftovers.sorted() == ["config.toml", "config.toml.osmates-backup"])
    }

    @Test func keepsTheModeOfAnOpenFile() throws {
        try write("{}\n", to: ".cursor/mcp.json", mode: 0o644)

        try install("cursor")

        #expect(try mode(of: ".cursor/mcp.json") == 0o644)
    }

    @Test func editsTheTargetOfASymbolicLink() throws {
        try write("{}\n", to: "dotfiles/zed.json")
        try FileManager.default.createDirectory(at: file(".config/zed"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: file(".config/zed/settings.json"), withDestinationURL: file("dotfiles/zed.json"))

        try install("zed")

        let link = try FileManager.default.destinationOfSymbolicLink(atPath: file(".config/zed/settings.json").path)
        #expect(link == file("dotfiles/zed.json").path)
        #expect(try read("dotfiles/zed.json").contains("\"context_servers\""))
    }

    @Test func refusesWhenTheFileChangedSinceThePlan() throws {
        try write("{}\n", to: ".cursor/mcp.json")
        let registrar = registrar()
        let plan = try registrar.plan(installing: osmates, in: client("cursor"))
        try write("{\"theme\": \"dark\"}\n", to: ".cursor/mcp.json")

        #expect(throws: ClientError.changedSincePlan(file(".cursor/mcp.json"))) { try registrar.apply(plan) }
        #expect(try read(".cursor/mcp.json") == "{\"theme\": \"dark\"}\n")
        #expect(!FileManager.default.fileExists(atPath: file(".cursor/mcp.json.osmates-backup").path))
    }

    @Test func refusesWhenAMissingFileAppearedSinceThePlan() throws {
        let registrar = registrar()
        let plan = try registrar.plan(installing: osmates, in: client("cursor"))
        try write("{}\n", to: ".cursor/mcp.json")

        #expect(throws: ClientError.changedSincePlan(file(".cursor/mcp.json"))) { try registrar.apply(plan) }
    }

    @Test func showsOnlyTheEntryInTheDiff() throws {
        try write(
            """
            {
              "mcpServers": {
                "github": {"command": "gh", "env": {"GITHUB_TOKEN": "ghp_secret"}},
                "osmates": {"command": "/old/osmates", "args": ["mcp"]}
              }
            }
            """, to: "Library/Application Support/Claude/claude_desktop_config.json")

        let plan = try registrar().plan(installing: osmates, in: client("claude-desktop"))

        let change = try #require(plan.changes.first)
        #expect(
            change.diff == """
                -    "osmates": {"command": "/old/osmates", "args": ["mcp"]}
                +    "osmates": {
                +      "command": "\(Self.path)",
                +      "args": ["mcp"]
                +    }
                """)
        #expect(change.backup == file("Library/Application Support/Claude/claude_desktop_config.json.osmates-backup"))
    }

    @Test func doesNothingWhenTheEntryIsCurrent() throws {
        try install("gemini")

        #expect(try registrar().plan(installing: osmates, in: client("gemini")).isEmpty)
    }

    @Test func uninstallRestoresTheFile() throws {
        let original = """
            {
              // Keep this.
              "mcpServers": {
                "linear": {"command": "npx"}
              },
              "theme": "dark"
            }

            """
        try write(original, to: ".gemini/settings.json")
        try install("gemini")
        let registrar = registrar()

        let plan = try registrar.plan(uninstallingFrom: client("gemini"))
        #expect(plan.changes.first?.after == nil)
        try registrar.apply(plan)

        #expect(try read(".gemini/settings.json") == original)
        #expect(try registrar.plan(uninstallingFrom: client("gemini")).isEmpty)
    }

    @Test func reportsWhetherAClientLooksInstalled() throws {
        #expect(try registrar().status(of: client("cursor")).isInstalled == false)
        try FileManager.default.createDirectory(at: file(".cursor"), withIntermediateDirectories: true)

        let status = try registrar().status(of: client("cursor"))

        #expect(status.isInstalled)
        #expect(status.registrations.isEmpty)
    }

    @Test func reportsAMalformedFile() throws {
        try write("{\n  \"mcpServers\": [\n}", to: ".cursor/mcp.json")

        #expect(throws: ClientError.self) { try registrar().status(of: client("cursor")) }
        #expect(throws: ClientError.self) { try registrar().plan(installing: osmates, in: client("cursor")) }
    }

    @Test func removesAntigravitysCachedTools() throws {
        for cache in ["antigravity", "antigravity-ide"] {
            try write("[]", to: ".gemini/\(cache)/mcp/osmates/tools.json")
        }
        try write("[]", to: ".gemini/antigravity/mcp/linear/tools.json")
        let registrar = registrar()

        let plan = try registrar.plan(uninstallingFrom: client("antigravity"))
        #expect(
            plan.removedDirectories.map(\.path) == [
                file(".gemini/antigravity/mcp/osmates").path, file(".gemini/antigravity-ide/mcp/osmates").path,
            ])
        try registrar.apply(plan)

        #expect(!FileManager.default.fileExists(atPath: file(".gemini/antigravity/mcp/osmates").path))
        #expect(!FileManager.default.fileExists(atPath: file(".gemini/antigravity-ide/mcp/osmates").path))
        #expect(FileManager.default.fileExists(atPath: file(".gemini/antigravity/mcp/linear/tools.json").path))
    }
}

@Suite struct ClaudeCodeTests {
    final class Runs: Sendable {
        let calls = Mutex<[[String]]>([])
    }

    let home: URL
    let claude: URL
    let runs = Runs()
    let registrar: ClientRegistrar
    let osmates = ServerCommand(path: "/bin/osmates", arguments: ["mcp", "--profile", "operator"])

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-claude-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        claude = home.appending(path: "bin/claude")
        try FileManager.default.createDirectory(
            at: claude.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        let runs = runs
        registrar = ClientRegistrar(home: home, environment: ["PATH": "/nonexistent:\(home.path)/bin"]) {
            executable, arguments in
            runs.calls.withLock { $0.append([executable.path] + arguments) }
        }
    }

    func client() throws -> MCPClient {
        try #require(registrar.client(withID: "claude-code"))
    }

    @Test func addsTheServerWithClaudesCommand() throws {
        let plan = try registrar.plan(installing: osmates, in: client())
        try registrar.apply(plan)

        let entry =
            #"{"type": "stdio", "command": "/bin/osmates", "args": ["mcp", "--profile", "operator"], "env": {}}"#
        #expect(runs.calls.withLock { $0 } == [[claude.path, "mcp", "add-json", "-s", "user", "osmates", entry]])
        #expect(plan.changes.first?.before == nil)
        #expect(plan.changes.first?.backup == nil)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".claude.json").path))
    }

    @Test func replacesAndRemovesAnExistingServer() throws {
        let configuration = home.appending(path: ".claude.json")
        let text = """
            {
              "numStartups": 3,
              "mcpServers": {
                "osmates": {
                  "type": "stdio",
                  "command": "/bin/osmates",
                  "args": ["mcp"],
                  "env": {}
                }
              }
            }
            """
        try Data(text.utf8).write(to: configuration)

        let replacing = try registrar.plan(installing: osmates, in: client())
        try registrar.apply(replacing)
        try registrar.apply(registrar.plan(uninstallingFrom: client()))

        let remove = [claude.path, "mcp", "remove", "-s", "user", "osmates"]
        let calls = runs.calls.withLock { $0 }
        #expect(
            calls.map { $0.prefix(3).joined(separator: " ") } == [
                "\(claude.path) mcp remove", "\(claude.path) mcp add-json", "\(claude.path) mcp remove",
            ])
        #expect(calls.first == remove)
        #expect(calls.last == remove)
        #expect(replacing.changes.first?.diff.contains("-      \"args\": [\"mcp\"],") == true)
        #expect(try String(contentsOf: configuration, encoding: .utf8) == text)
        let status = try registrar.status(of: client())
        #expect(status.isInstalled)
        #expect(status.registrations.first?.command == ServerCommand(path: "/bin/osmates", arguments: ["mcp"]))
    }

    @Test func needsClaudeOnThePath() throws {
        let registrar = ClientRegistrar(home: home, environment: ["PATH": "/nonexistent"])
        let client = try #require(registrar.client(withID: "claude-code"))

        #expect(throws: ClientError.commandNotFound("claude")) { try registrar.plan(installing: osmates, in: client) }
        #expect(try registrar.plan(uninstallingFrom: client).isEmpty)
    }
}
