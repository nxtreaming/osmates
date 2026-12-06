import Foundation
import OSMatesClients
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct ClientRegistrarTests {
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
    // As Hermes Agent writes its config.yaml, with another server's token.
    static let hermesConfiguration = """
        _config_version: 52
        model:
          default: anthropic/claude-sonnet-4.5
          provider: openrouter
        toolsets:
          - hermes-cli
        system_prompt: |
          You are Hermes.
        mcp_servers:
          github:
            command: npx
            args:
              - -y
              - '@modelcontextprotocol/server-github'
            env:
              GITHUB_PERSONAL_ACCESS_TOKEN: ghp_secret
            enabled: true
        terminal:
          backend: local

        """
    static let hermesEntry = """
          osmates:
            command: "\(path)"
            args: ["mcp"]
            enabled: true
            elicitation:
              enabled: false

        """

    let home: URL
    let osmates = ServerCommand(path: path, arguments: ["mcp"])

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-clients-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func registrar(
        _ environment: [String: String] = [:], run: @escaping ClientRegistrar.Runner = { _, _, _ in }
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

    func install(_ id: String, _ command: ServerCommand? = nil) async throws {
        let registrar = registrar()
        try await registrar.apply(registrar.plan(installing: command ?? osmates, in: client(id, registrar)))
    }

    @Test(arguments: shapes)
    func writesEachClientsEntry(_ shape: Shape) async throws {
        try await install(shape.client)

        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: file(shape.file))) as? NSDictionary
        let entry = shape.keys.reduce(written) { $0?[$1] as? NSDictionary }?["osmates"] as? NSDictionary
        let expected = try JSONSerialization.jsonObject(with: Data(shape.entry.utf8)) as? NSDictionary
        #expect(entry == expected)
        #expect(try mode(of: shape.file) == 0o600)
        let status = try registrar().status(of: client(shape.client))
        #expect(status.registrations.first { $0.file == file(shape.file) }?.command == osmates)
    }

    @Test(arguments: tables)
    func writesEachClientsTable(_ id: String, _ path: String) async throws {
        try await install(id, ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "read-only"]))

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
        #expect(try files("claude-code", ["CLAUDE_CONFIG_DIR": "/cc"]) == ["/cc/.claude.json"])
        #expect(try files("claude-code", [:]) == [file(".claude.json").path])
        #expect(try files("hermes", ["HERMES_HOME": "/h"]) == ["/h/config.yaml"])
        #expect(try files("hermes", ["HERMES_HOME": " "]) == [file(".hermes/config.yaml").path])
        #expect(try files("hermes", ["HERMES_DATA_DIR_SUFFIX": "-canary"]) == [file(".hermes-canary/config.yaml").path])
    }

    @Test func writesHermesEntry() async throws {
        try await install("hermes", ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "read-only"]))

        #expect(
            try read(".hermes/config.yaml") == """
                mcp_servers:
                  osmates:
                    command: "\(Self.path)"
                    args: ["mcp", "--profile", "read-only"]
                    enabled: true
                    elicitation:
                      enabled: false

                """)
        #expect(try mode(of: ".hermes/config.yaml") == 0o600)
        #expect(try mode(of: ".hermes") == 0o700)
        let registration = try registrar().status(of: client("hermes")).registrations.first
        #expect(registration?.file == file(".hermes/config.yaml"))
        #expect(registration?.command == ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "read-only"]))

        let moved = registrar(["HERMES_HOME": "~/work/agents/hermes"])
        try await moved.apply(moved.plan(installing: osmates, in: client("hermes", moved)))
        try FileManager.default.createDirectory(at: file("made"), withIntermediateDirectories: false)
        #expect(try mode(of: "work/agents/hermes") == 0o700)
        #expect(try mode(of: "work/agents") == mode(of: "made"))
        #expect(try mode(of: "work") == mode(of: "made"))
    }

    // The config.yaml a bare `hermes` reads: HERMES_HOME's, the live profile `hermes profile use` picked, or the root's.
    @Test func findsHermesConfiguration() throws {
        func located(_ environment: [String: String] = [:]) throws -> String? {
            try client("hermes", registrar(environment)).configurationFiles.first?.path
        }
        let folder = home.path
        let root = file(".hermes/config.yaml").path
        #expect(try located() == root)
        #expect(try located(["HERMES_HOME": "\(folder)/h"]) == "\(folder)/h/config.yaml")
        #expect(try located(["HERMES_HOME": "$X/h", "X": folder]) == "\(folder)/h/config.yaml")
        #expect(try located(["HERMES_HOME": "${X}/h", "X": folder]) == "\(folder)/h/config.yaml")
        #expect(try located(["HERMES_HOME": "\(folder)/$UNSET/h"]) == "\(folder)/$UNSET/h/config.yaml")
        #expect(try located(["HERMES_HOME": "~/h"]) == file("h/config.yaml").path)
        #expect(try located(["HERMES_HOME": "\(folder)/r/profiles/work"]) == "\(folder)/r/profiles/work/config.yaml")
        #expect(try located(["HERMES_DATA_DIR_SUFFIX": "-canary"]) == file(".hermes-canary/config.yaml").path)

        try write("\u{FEFF}Work\n", to: ".hermes/active_profile")
        try write("", to: ".hermes/profiles/work/.env")
        #expect(try located() == file(".hermes/profiles/work/config.yaml").path)
        try FileManager.default.removeItem(at: file(".hermes/profiles/work/.env"))
        #expect(try located() == root)
        try FileManager.default.createSymbolicLink(
            at: file(".hermes/profiles/work/auth.json"), withDestinationURL: file("missing.json"))
        #expect(try located() == file(".hermes/profiles/work/config.yaml").path)
        try write("deleted\n", to: ".hermes/profiles/.deleted/work")
        #expect(try located() == root)
        for name in ["default", "../x", "Work!"] {
            try write(name, to: ".hermes/active_profile")
            try write("", to: ".hermes/profiles/\(name.lowercased())/config.yaml")
            #expect(try located() == root, "\(name)")
        }

        try write("work", to: "r/active_profile")
        try write("", to: "r/profiles/work/SOUL.md")
        #expect(try located(["HERMES_HOME": "\(folder)/r"]) == "\(folder)/r/profiles/work/config.yaml")
        try write("work", to: ".hermes/active_profile")
        try write("other", to: ".hermes/sub/active_profile")
        try write("", to: ".hermes/sub/profiles/work/state.db")
        try write("", to: ".hermes/sub/profiles/other/state.db")
        #expect(try located(["HERMES_HOME": "~/.hermes/sub"]) == file(".hermes/sub/profiles/work/config.yaml").path)
        try FileManager.default.createSymbolicLink(at: file("link"), withDestinationURL: file(".hermes"))
        #expect(try located(["HERMES_HOME": "~/link/sub"]) == file("link/sub/profiles/work/config.yaml").path)
        try write("other", to: ".hermes2/sub/active_profile")
        try write("", to: ".hermes2/sub/profiles/other/state.db")
        #expect(try located(["HERMES_HOME": "~/.hermes2/sub"]) == file(".hermes2/sub/profiles/other/config.yaml").path)
        #expect(try client("hermes").locatedBy == ["HERMES_HOME", "HERMES_DATA_DIR_SUFFIX"])
    }

    // Hermes refuses a named profile with no folder or with a tombstone, and a config.yaml there would make it live.
    @Test func refusesAHermesProfileThatIsMissing() async throws {
        func refused(_ home: String) throws -> String? {
            let registrar = registrar(["HERMES_HOME": home])
            let hermes = try client("hermes", registrar)
            let error = #expect(throws: ClientError.self) { try registrar.plan(installing: osmates, in: hermes) }
            guard case .missingProfile(let folder)? = error else { return nil }
            return folder.path
        }
        #expect(try refused("~/.hermes/profiles/typo") == file(".hermes/profiles/typo").path)
        #expect(try refused("~/r/profiles/work") == file("r/profiles/work").path)
        try write("", to: ".hermes/profiles/gone/.env")
        try write("deleted\n", to: ".hermes/profiles/.deleted/gone")
        #expect(try refused("~/.hermes/profiles/gone") == file(".hermes/profiles/gone").path)
        #expect(try refused("~/.hermes/profiles/gone/sub") == file(".hermes/profiles/gone").path)
        #expect(!FileManager.default.fileExists(atPath: file(".hermes/profiles/typo").path))
        #expect(
            ClientError.missingProfile(file(".hermes/profiles/typo")).description
                == "Hermes Agent has no profile at \(file(".hermes/profiles/typo").path), so nothing was written. "
                + "Make it with: hermes profile create typo")
        let typo = registrar(["HERMES_HOME": "~/.hermes/profiles/typo"])
        #expect(try typo.plan(uninstallingFrom: client("hermes", typo)).isEmpty)

        try FileManager.default.createDirectory(at: file(".hermes/profiles/work"), withIntermediateDirectories: true)
        let work = registrar(["HERMES_HOME": "~/.hermes/profiles/work"])
        let plan = try work.plan(installing: osmates, in: client("hermes", work))
        #expect(plan.changes.map(\.file.path) == [file(".hermes/profiles/work/config.yaml").path])
        // No file marks `n` as a Hermes home, so this `profiles` is any folder's.
        let other = registrar(["HERMES_HOME": "~/n/profiles/work/sub"])
        try await other.apply(other.plan(installing: osmates, in: client("hermes", other)))
        #expect(try read("n/profiles/work/sub/config.yaml") == "mcp_servers:\n" + Self.hermesEntry)
    }

    // The app keeps one registrar, so the profile `hermes profile use` picks later is the one it plans for.
    @Test func clientsFollowTheDisk() throws {
        let registrar = registrar()
        #expect(try client("hermes", registrar).configurationFiles.map(\.path) == [file(".hermes/config.yaml").path])
        try write("model:\n  default: x\n", to: ".hermes/profiles/work/config.yaml")
        try write("work\n", to: ".hermes/active_profile")

        let plan = try registrar.plan(installing: osmates, in: client("hermes", registrar))

        #expect(plan.changes.map(\.file.path) == [file(".hermes/profiles/work/config.yaml").path])
    }

    @Test func showsOnlyTheHermesEntryInTheDiff() throws {
        try write(Self.hermesConfiguration, to: ".hermes/config.yaml", mode: 0o600)

        let change = try #require(try registrar().plan(installing: osmates, in: client("hermes")).changes.first)

        #expect(change.before == nil)
        #expect(change.after == Self.hermesEntry)
        #expect(change.diff == Self.hermesEntry.split(separator: "\n").map { "+" + $0 }.joined(separator: "\n"))
        #expect(change.lines.map(\.text) == Self.hermesEntry.split(separator: "\n").map(String.init))
        #expect(!change.diff.contains("ghp_secret"))
        #expect(change.backup == file(".hermes/config.yaml.osmates-backup"))
    }

    @Test func backsUpHermesConfigurationAndRestoresIt() async throws {
        let original = Self.hermesConfiguration
        try write(original, to: ".hermes/config.yaml", mode: 0o600)

        try await install("hermes")

        let installed = try read(".hermes/config.yaml")
        #expect(installed == original.replacing("    enabled: true\n", with: "    enabled: true\n" + Self.hermesEntry))
        #expect(try read(".hermes/config.yaml.osmates-backup") == original)
        #expect(try mode(of: ".hermes/config.yaml.osmates-backup") == 0o600)
        #expect(try mode(of: ".hermes/config.yaml") == 0o600)

        let operatorProfile = ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "operator"])
        let change = try #require(try registrar().plan(installing: operatorProfile, in: client("hermes")).changes.first)
        #expect(
            change.lines.filter { $0.kind != .unchanged }.map(\.text) == [
                #"    args: ["mcp"]"#, #"    args: ["mcp", "--profile", "operator"]"#,
            ])
        try await install("hermes", operatorProfile)
        #expect(try read(".hermes/config.yaml.osmates-backup") == installed)

        let registrar = registrar()
        try await registrar.apply(registrar.plan(uninstallingFrom: client("hermes", registrar)))
        #expect(try read(".hermes/config.yaml") == original)
        #expect(try mode(of: ".hermes/config.yaml") == 0o600)
        #expect(try registrar.plan(uninstallingFrom: client("hermes", registrar)).isEmpty)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file(".hermes").path)
        #expect(leftovers.sorted() == ["config.yaml", "config.yaml.osmates-backup"])
    }

    // `hermes mcp configure` keeps the tools a person picked in the entry, beside the four values osmates sets.
    @Test func keepsHermesSettingsOnTheEntry() async throws {
        let text = """
            mcp_servers:
              osmates:
                command: \(Self.path)
                args: [mcp]
                enabled: false
                tools:
                  include:
                    - screen_capture
                # Calls take at most this long.
                timeout: 120
                trust: untrusted

            """
        try write(text, to: ".hermes/config.yaml", mode: 0o600)

        let change = try #require(try registrar().plan(installing: osmates, in: client("hermes")).changes.first)

        let differing = change.lines.filter { $0.kind != .unchanged }
        #expect(differing.map(\.kind) == [.removed, .added, .added, .added])
        #expect(
            differing.map(\.text) == [
                "    enabled: false", "    enabled: true", "    elicitation:", "      enabled: false",
            ])
        try await install("hermes")
        #expect(
            try read(".hermes/config.yaml")
                == text.replacing("enabled: false", with: "enabled: true")
                .replacing("trust: untrusted\n", with: "trust: untrusted\n    elicitation:\n      enabled: false\n"))
        #expect(try registrar().plan(installing: osmates, in: client("hermes")).isEmpty)

        let operatorProfile = ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "operator"])
        let profile = try #require(
            try registrar().plan(installing: operatorProfile, in: client("hermes")).changes.first)
        #expect(profile.lines.filter { $0.kind != .unchanged }.map(\.text).allSatisfy { $0.hasPrefix("    args: ") })

        let registrar = registrar()
        try await registrar.apply(registrar.plan(uninstallingFrom: client("hermes", registrar)))
        #expect(try read(".hermes/config.yaml") == "")
    }

    @Test func replacesAHermesEntryItCannotRead() throws {
        let text = "mcp_servers:\n  osmates:\n    command: /old/osmates\n    description: |\n      Drives machines.\n"
        try write(text, to: ".hermes/config.yaml")

        let change = try #require(try registrar().plan(installing: osmates, in: client("hermes")).changes.first)

        #expect(
            change.lines.filter { $0.kind == .removed }.map(\.text) == [
                "    command: /old/osmates", "    description: |", "      Drives machines.",
            ])
        #expect(change.after == Self.hermesEntry)
    }

    // An `osmates` that is no mapping is replaced whole, and the anchor another server defines stays.
    @Test(arguments: [
        "  osmates: *ref\n", "  osmates: /old/osmates\n", "  osmates: [mcp]\n", "  osmates:\n  - mcp\n",
        "  osmates: !!map\n    command: x\n",
    ])
    func replacesAHermesEntryThatIsNoMapping(_ entry: String) async throws {
        let servers = "mcp_servers:\n  github: &ref\n    command: npx\n"
        try write(servers + entry + "terminal: y\n", to: ".hermes/config.yaml")

        let change = try #require(try registrar().plan(installing: osmates, in: client("hermes")).changes.first)

        #expect(change.before == entry)
        #expect(change.after == Self.hermesEntry)
        try await install("hermes")
        #expect(try read(".hermes/config.yaml") == servers + Self.hermesEntry + "terminal: y\n")
    }

    // Hermes loads no server whose `enabled` reads as off, so the app and `osmates mcp clients` offer to connect it.
    @Test(arguments: ["false", "off", "0", "'No'"])
    func turnedOffHermesEntryIsNotRegistered(_ enabled: String) throws {
        let entry = Self.hermesEntry.replacing("    enabled: true\n", with: "    enabled: \(enabled)\n")
        try write("mcp_servers:\n" + entry, to: ".hermes/config.yaml")

        #expect(try registrar().status(of: client("hermes")).registrations.isEmpty)
        let change = try #require(try registrar().plan(installing: osmates, in: client("hermes")).changes.first)
        #expect(
            change.lines.filter { $0.kind != .unchanged }.map(\.text) == [
                "    enabled: \(enabled)", "    enabled: true",
            ])
    }

    @Test func turnedOffClineEntryIsNotRegistered() throws {
        let path = ".cline/data/settings/cline_mcp_settings.json"
        let entry = #"{"transport": {"type": "stdio", "command": "\#(Self.path)", "args": ["mcp"]}, "disabled": true}"#
        try write(#"{"mcpServers": {"osmates": \#(entry)}}"#, to: path)

        #expect(try registrar().status(of: client("cline")).registrations.isEmpty)
        try write(#"{"mcpServers": {"osmates": \#(entry.replacing("true", with: "false"))}}"#, to: path)
        #expect(try registrar().status(of: client("cline")).registrations.map(\.command) == [osmates])
    }

    // As `hermes mcp add` writes it: Hermes loads it, so it is registered, and an install adds only the elicitation.
    @Test func registersAHermesEntryWithoutElicitation() throws {
        try write(
            """
            mcp_servers:
              osmates:
                command: \(Self.path)
                args:
                - mcp
                - --profile
                - operator
                enabled: true

            """, to: ".hermes/config.yaml")

        let operatorProfile = ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "operator"])
        #expect(try registrar().status(of: client("hermes")).registrations.map(\.command) == [operatorProfile])
        let change = try #require(
            try registrar().plan(installing: operatorProfile, in: client("hermes")).changes.first)
        #expect(
            change.lines.filter { $0.kind != .unchanged }.map(\.text) == ["    elicitation:", "      enabled: false"])
    }

    // Only `enabled` of the person's own `elicitation` changes; an inline one is refused, as only a block is edited.
    @Test func setsElicitationInThePersonsMapping() async throws {
        let text = """
            mcp_servers:
              osmates:
                command: "\(Self.path)"
                args: ["mcp"]
                enabled: true
                elicitation:
                  enabled: true
                  timeout: 60

            """
        try write(text, to: ".hermes/config.yaml")

        let change = try #require(try registrar().plan(installing: osmates, in: client("hermes")).changes.first)
        #expect(
            change.lines.filter { $0.kind != .unchanged }.map(\.text) == [
                "      enabled: true", "      enabled: false",
            ])
        try await install("hermes")
        #expect(
            try read(".hermes/config.yaml") == text.replacing("      enabled: true\n", with: "      enabled: false\n"))
        #expect(try registrar().plan(installing: osmates, in: client("hermes")).isEmpty)

        let inline = text.replacing(
            "    elicitation:\n      enabled: true\n      timeout: 60\n",
            with: "    elicitation: {enabled: true, timeout: 60}\n")
        try write(inline, to: ".hermes/config.yaml")
        #expect(
            throws: ClientError.malformedFile(
                file(".hermes/config.yaml"), "line 6: elicitation is an inline mapping, not an indented block.")
        ) { try registrar().plan(installing: osmates, in: client("hermes")) }
    }

    // ruamel writes a list it made as a block, at offset 2.
    @Test func readsHermesOwnRewrite() throws {
        try write(
            """
            mcp_servers:
              osmates:
                command: \(Self.path)
                args:
                  - mcp
                enabled: true
                elicitation:
                  enabled: false

            """, to: ".hermes/config.yaml")

        #expect(try registrar().plan(installing: osmates, in: client("hermes")).isEmpty)
        let readOnly = ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "read-only"])
        let change = try #require(try registrar().plan(installing: readOnly, in: client("hermes")).changes.first)
        #expect(
            change.lines.filter { $0.kind != .unchanged }.map(\.text) == [
                "    args:", "      - mcp", #"    args: ["mcp", "--profile", "read-only"]"#,
            ])
    }

    @Test func refusesHermesFilesItCannotEdit() async throws {
        let configuration = file(".hermes/config.yaml")
        let inline = "mcp_servers: {github: {command: npx}}\n"
        try write(inline, to: ".hermes/config.yaml")
        let refusal = ClientError.malformedFile(
            configuration, "line 1: mcp_servers is an inline mapping, not an indented block.")

        #expect(throws: refusal) { try registrar().status(of: client("hermes")) }
        #expect(throws: refusal) { try registrar().plan(installing: osmates, in: client("hermes")) }
        #expect(throws: refusal) { try registrar().plan(uninstallingFrom: client("hermes")) }
        #expect(try read(".hermes/config.yaml") == inline)

        try write("mcp_servers:\n  osmates: {command: x, args: [mcp]}\n", to: ".hermes/config.yaml")
        #expect(
            throws: ClientError.malformedFile(
                configuration, "line 2: osmates is an inline mapping, not an indented block.")
        ) { try registrar().plan(installing: osmates, in: client("hermes")) }
        let registrar = registrar()
        try await registrar.apply(registrar.plan(uninstallingFrom: client("hermes", registrar)))
        #expect(try read(".hermes/config.yaml") == "")
    }

    // Claude Code keeps .claude.json in CLAUDE_CONFIG_DIR, with what ~/.claude holds.
    @Test func readsClaudeCodeWhereCLAUDE_CONFIG_DIRSays() throws {
        let folder = file("claude-config")
        try write(
            #"{"mcpServers": {"osmates": {"type": "stdio", "command": "\#(Self.path)", "args": ["mcp"], "env": {}}}}"#,
            to: "claude-config/.claude.json")
        let moved = registrar(["CLAUDE_CONFIG_DIR": folder.path])
        let claude = try client("claude-code", moved)
        #expect(claude.locatedBy == ["CLAUDE_CONFIG_DIR"])
        let status = try moved.status(of: claude)
        #expect(status.isInstalled)
        #expect(status.registrations.map(\.file) == [folder.appending(path: ".claude.json")])
        #expect(status.registrations.first?.command == osmates)
        #expect(try registrar().status(of: client("claude-code")).registrations.isEmpty)
    }

    // Read Only in place of Full changes only the arguments' line of a fresh file's entry.
    @Test func linesShowOnlyWhatDiffers() async throws {
        try await install("cursor")
        let readOnly = ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "read-only"])
        let change = try #require(try registrar().plan(installing: readOnly, in: client("cursor")).changes.first)
        let differing = change.lines.filter { $0.kind != .unchanged }
        #expect(differing.map(\.kind) == [.removed, .added])
        #expect(differing.allSatisfy { $0.text.contains("\"args\"") })
        #expect(differing.last?.text.contains("read-only") == true)
        #expect(change.lines.contains { $0.kind == .unchanged && $0.text.contains("\"command\"") })
    }

    @Test func prefersAnExistingOpenCodeJSONC() async throws {
        try write("{\n  // mine\n}\n", to: ".config/opencode/opencode.jsonc")

        try await install("opencode")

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

    @Test func backsUpTheFileAndKeepsItsMode() async throws {
        let original = "model = \"gpt-5\"\n"
        try write(original, to: ".codex/config.toml", mode: 0o600)

        try await install("codex")

        #expect(try read(".codex/config.toml.osmates-backup") == original)
        #expect(try mode(of: ".codex/config.toml.osmates-backup") == 0o600)
        #expect(try mode(of: ".codex/config.toml") == 0o600)
        let installed = try read(".codex/config.toml")
        #expect(installed.hasPrefix(original + "\n[mcp_servers.osmates]\n"))

        try await install("codex", ServerCommand(path: Self.path, arguments: ["mcp", "--profile", "operator"]))

        #expect(try read(".codex/config.toml.osmates-backup") == installed)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file(".codex").path)
        #expect(leftovers.sorted() == ["config.toml", "config.toml.osmates-backup"])
    }

    @Test func keepsTheModeOfAnOpenFile() async throws {
        try write("{}\n", to: ".cursor/mcp.json", mode: 0o644)

        try await install("cursor")

        #expect(try mode(of: ".cursor/mcp.json") == 0o644)
    }

    @Test func editsTheTargetOfASymbolicLink() async throws {
        try write("{}\n", to: "dotfiles/zed.json")
        try FileManager.default.createDirectory(at: file(".config/zed"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: file(".config/zed/settings.json"), withDestinationURL: file("dotfiles/zed.json"))

        try await install("zed")

        let link = try FileManager.default.destinationOfSymbolicLink(atPath: file(".config/zed/settings.json").path)
        #expect(link == file("dotfiles/zed.json").path)
        #expect(try read("dotfiles/zed.json").contains("\"context_servers\""))
    }

    @Test func refusesWhenTheFileChangedSinceThePlan() async throws {
        try write("{}\n", to: ".cursor/mcp.json")
        let registrar = registrar()
        let plan = try registrar.plan(installing: osmates, in: client("cursor"))
        try write("{\"theme\": \"dark\"}\n", to: ".cursor/mcp.json")

        await #expect(throws: ClientError.changedSincePlan(file(".cursor/mcp.json"))) {
            try await registrar.apply(plan)
        }
        #expect(try read(".cursor/mcp.json") == "{\"theme\": \"dark\"}\n")
        #expect(!FileManager.default.fileExists(atPath: file(".cursor/mcp.json.osmates-backup").path))
    }

    @Test func refusesWhenAMissingFileAppearedSinceThePlan() async throws {
        let registrar = registrar()
        let plan = try registrar.plan(installing: osmates, in: client("cursor"))
        try write("{}\n", to: ".cursor/mcp.json")

        await #expect(throws: ClientError.changedSincePlan(file(".cursor/mcp.json"))) {
            try await registrar.apply(plan)
        }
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

    @Test func doesNothingWhenTheEntryIsCurrent() async throws {
        try await install("gemini")

        #expect(try registrar().plan(installing: osmates, in: client("gemini")).isEmpty)
    }

    @Test func uninstallRestoresTheFile() async throws {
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
        try await install("gemini")
        let registrar = registrar()

        let plan = try registrar.plan(uninstallingFrom: client("gemini"))
        #expect(plan.changes.first?.after == nil)
        try await registrar.apply(plan)

        #expect(try read(".gemini/settings.json") == original)
        #expect(try registrar.plan(uninstallingFrom: client("gemini")).isEmpty)
    }

    // Two Macs whose names give one entry name: the second is refused rather than taking the first's entry, by install
    // and uninstall alike, and goes beside it by its id, and the local server stays throughout (ADR-0151 point 6).
    @Test func aMacsEntryNeverTakesAnotherMacsOrTheLocalServers() async throws {
        func servers() throws -> [String: [String]] {
            let written = try JSONSerialization.jsonObject(with: Data(contentsOf: file(".cursor/mcp.json")))
            let entries = (written as? [String: Any])?["mcpServers"] as? [String: [String: Any]] ?? [:]
            return entries.mapValues { $0["args"] as? [String] ?? [] }
        }
        #expect(ServerCommand.entryName(mac: "Mac A") == ServerCommand.entryName(mac: "Mac-A"))
        #expect(ServerCommand.entryName(mac: "工作室") == ServerCommand.entryName(mac: "Mac"))
        try await install("cursor")
        try await install("cursor", .osmates(path: Self.path, profile: .full, mac: "Mac A"))
        let registrar = registrar()
        let cursor = try client("cursor", registrar)
        let refusal = ClientError.otherMacsEntry(file(".cursor/mcp.json"), name: "osmates-mac-a", mac: "Mac A")
        #expect(throws: refusal) {
            try registrar.plan(installing: .osmates(path: Self.path, profile: .full, mac: "Mac-A"), in: cursor)
        }
        #expect(throws: refusal) { try registrar.plan(uninstallingFrom: cursor, mac: "Mac-A") }

        try await install("cursor", .osmates(path: Self.path, profile: .full, mac: "mac-0123456789ab"))
        try await install("cursor", .osmates(path: Self.path, profile: .operator, mac: "Mac A"))
        #expect(
            try servers() == [
                "osmates": ["mcp"], "osmates-mac-a": ["mcp", "--mac", "Mac A", "--profile", "operator"],
                "osmates-mac-0123456789ab": ["mcp", "--mac", "mac-0123456789ab"],
            ])

        try await registrar.apply(registrar.plan(uninstallingFrom: cursor, mac: "Mac A"))
        #expect(
            try servers() == ["osmates": ["mcp"], "osmates-mac-0123456789ab": ["mcp", "--mac", "mac-0123456789ab"]])
        #expect(try registrar.status(of: cursor).registrations.first?.command == osmates)
    }

    // A server of that name that OSMates didn't register for a Mac stays the person's.
    @Test func aMacsEntryNeverTakesAServerOSMatesDidNotRegister() throws {
        let original = #"{"mcpServers": {"osmates-studio": {"command": "npx", "args": ["studio-server"]}}}"#
        try write(original, to: ".cursor/mcp.json")
        let refusal = ClientError.otherMacsEntry(file(".cursor/mcp.json"), name: "osmates-studio", mac: nil)
        #expect(throws: refusal) {
            try registrar().plan(
                installing: .osmates(path: Self.path, profile: .full, mac: "Studio"), in: client("cursor"))
        }
        #expect(throws: refusal) { try registrar().plan(uninstallingFrom: client("cursor"), mac: "Studio") }
        #expect(try read(".cursor/mcp.json") == original)
    }

    // The welcome's agents page shows a Mac app's own icon, and a command's symbol.
    @Test func macAppsNameTheirBundles() throws {
        #expect(try client("cursor").applications == ["com.todesktop.230313mzl4w4u92"])
        #expect(try client("vscode").applications == ["com.microsoft.VSCode"])
        #expect(try client("zed").applications.first == "dev.zed.Zed")
        #expect(try client("claude-desktop").applications == ["com.anthropic.claudefordesktop"])
        #expect(try client("xcode").applications == ["com.apple.dt.Xcode"])
        #expect(try client("claude-code").applications.isEmpty && client("codex").applications.isEmpty)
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

    @Test func removesAntigravitysCachedTools() async throws {
        for cache in ["antigravity", "antigravity-ide"] {
            try write("[]", to: ".gemini/\(cache)/mcp/osmates/tools.json")
        }
        try write("[]", to: ".gemini/antigravity/mcp/linear/tools.json")
        try write("[]", to: ".gemini/antigravity/mcp/osmates-studio/tools.json")
        let registrar = registrar()

        let plan = try registrar.plan(uninstallingFrom: client("antigravity"))
        #expect(
            plan.removedDirectories.map(\.path) == [
                file(".gemini/antigravity/mcp/osmates").path, file(".gemini/antigravity-ide/mcp/osmates").path,
            ])
        try await registrar.apply(plan)

        #expect(!FileManager.default.fileExists(atPath: file(".gemini/antigravity/mcp/osmates").path))
        #expect(!FileManager.default.fileExists(atPath: file(".gemini/antigravity-ide/mcp/osmates").path))
        #expect(FileManager.default.fileExists(atPath: file(".gemini/antigravity/mcp/linear/tools.json").path))

        // A Mac's entry has its own folder, which goes with that entry alone.
        let studio = try registrar.plan(uninstallingFrom: client("antigravity"), mac: "Studio")
        #expect(studio.removedDirectories.map(\.path) == [file(".gemini/antigravity/mcp/osmates-studio").path])
        try await registrar.apply(studio)
        #expect(!FileManager.default.fileExists(atPath: file(".gemini/antigravity/mcp/osmates-studio").path))
        #expect(FileManager.default.fileExists(atPath: file(".gemini/antigravity/mcp/linear/tools.json").path))
    }
}

@Suite(.timeLimit(.minutes(1))) struct ClaudeCodeTests {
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
            executable, arguments, _ in
            runs.calls.withLock { $0.append([executable.path] + arguments) }
        }
    }

    func client() throws -> MCPClient {
        try #require(registrar.client(withID: "claude-code"))
    }

    @Test func addsTheServerWithClaudesCommand() async throws {
        let plan = try registrar.plan(installing: osmates, in: client())
        try await registrar.apply(plan)

        let entry =
            #"{"type": "stdio", "command": "/bin/osmates", "args": ["mcp", "--profile", "operator"], "env": {}}"#
        #expect(runs.calls.withLock { $0 } == [[claude.path, "mcp", "add-json", "-s", "user", "osmates", entry]])
        #expect(plan.changes.first?.before == nil)
        #expect(plan.changes.first?.backup == nil)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".claude.json").path))
    }

    @Test func replacesAndRemovesAnExistingServer() async throws {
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
        try await registrar.apply(replacing)
        try await registrar.apply(registrar.plan(uninstallingFrom: client()))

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
        let registrar = ClientRegistrar(
            home: home, environment: ["PATH": "/nonexistent"], searchFolders: [URL(filePath: "/nonexistent")])
        let client = try #require(registrar.client(withID: "claude-code"))

        #expect(throws: ClientError.commandNotFound("claude")) { try registrar.plan(installing: osmates, in: client) }
        #expect(try registrar.plan(uninstallingFrom: client).isEmpty)
    }
}
