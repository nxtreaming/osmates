import CryptoKit
import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// AG-01, AG-18, AG-22: real MCP clients, headless, against a machine that shows the test pattern. A client passes when
// its model reads the yellow square's colour and place from screen_capture's image alone, which Codex drops when a
// result also has structured content (openai/codex#10334). They call models, so they run only for the clients
// OSMATES_CONTRACT_CLIENTS names, such as "claude,codex,gemini,cursor,hermes"; `make contract` runs them.
extension IntegrationTests {
    @Suite struct ClientContract {
        static let clients = Set(
            (IntegrationEnvironment.setting("OSMATES_CONTRACT_CLIENTS") ?? "").split(separator: ",").map(
                String.init))

        let environment = IntegrationEnvironment.current

        static func prompt(_ machine: String) -> String {
            """
            Use only the osmates MCP tools. Call screen_capture once for the virtual machine named \(machine), with \
            max_long_edge 1024 and format png. The image shows a dark blue background and one solid square. Reply \
            with one line and nothing else: COLOR=<the square's colour in one word>; X=<x of its top-left corner in \
            display pixels>; Y=<y of its top-left corner in display pixels>
            """
        }

        func startMachine(_ name: String, in environment: IntegrationEnvironment) async throws -> VirtualMachineSpec {
            let machine = try environment.makeMachine(named: name, display: DisplaySpec(width: 1024, height: 768))
            try environment.start(machine)
            _ = try #require(
                try await environment.waitForConsole(machine.spec, containing: "OSMATES-TEST-GUEST display"))
            return machine.spec
        }

        // The model's answer, as three values, within a few pixels.
        func check(_ answer: String) {
            let fields = Dictionary(
                answer.split(separator: ";").compactMap { field -> (String, String)? in
                    let parts = field.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { return nil }
                    return (
                        parts[0].trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                        parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                }, uniquingKeysWith: { first, _ in first })
            #expect(fields["COLOR"]?.lowercased().contains("yellow") == true, "\(answer)")
            #expect(fields["X"].flatMap { Int($0) }.map { abs($0 - 200) <= 15 } == true, "\(answer)")
            #expect(fields["Y"].flatMap { Int($0) }.map { abs($0 - 100) <= 15 } == true, "\(answer)")
        }

        func program(_ name: String) throws -> URL {
            let path = try IntegrationEnvironment.run(URL(filePath: "/usr/bin/which"), [name])
            return URL(filePath: path.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        // The person allows the client before its first call, by its program; a client a script runs in an interpreter is
        // the interpreter (ADR-0077).
        func allow(_ programs: [String], on machine: String, in environment: IntegrationEnvironment) throws {
            for name in programs {
                try environment.allowAgents(on: machine, scopes: [.observe], client: try program(name).path)
            }
        }

        var server: [String: Any] {
            get throws { ["command": try #require(environment).cli.path, "args": ["mcp"]] }
        }

        // A workspace whose configuration file, at a path relative to it, registers osmates.
        func workspace(_ name: String, configuration path: String, _ contents: [String: Any]) throws -> URL {
            let environment = try #require(environment)
            let workspace = environment.workDirectory.appending(path: name, directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: workspace)
            let file = workspace.appending(path: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: contents).write(to: file)
            return workspace
        }

        // The `result` text of a one-object JSON reply, which Claude Code and Cursor's agent print.
        func result(of output: String, key: String = "result") throws -> String {
            let reply = try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
            return try #require(reply[key] as? String, "\(output)")
        }

        @Test(.enabled(if: clients.contains("claude")), .timeLimit(.minutes(10)))
        func claudeCodeSeesTheScreen() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine("contract-claude", in: environment)
            defer { environment.stop(spec) }
            try allow(["claude"], on: spec.name, in: environment)
            let configuration = try JSONSerialization.data(withJSONObject: ["mcpServers": ["osmates": server]])

            let output = try IntegrationEnvironment.run(
                try program("claude"),
                [
                    "-p", Self.prompt(spec.name), "--mcp-config", String(decoding: configuration, as: UTF8.self),
                    "--strict-mcp-config", "--allowedTools", "mcp__osmates__screen_capture", "--output-format", "json",
                ])

            check(try result(of: output))
        }

        @Test(.enabled(if: clients.contains("codex")), .timeLimit(.minutes(10)))
        func codexSeesTheScreen() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine("contract-codex", in: environment)
            defer { environment.stop(spec) }
            try allow(["codex"], on: spec.name, in: environment)
            let answer = environment.workDirectory.appending(path: "contract-codex.txt")
            defer { try? FileManager.default.removeItem(at: answer) }

            try IntegrationEnvironment.run(
                try program("codex"),
                [
                    "exec", "--skip-git-repo-check", "--sandbox", "read-only",
                    "-c", "mcp_servers.osmates.command=\"\(environment.cli.path)\"",
                    "-c", "mcp_servers.osmates.args=[\"mcp\"]", "-o", answer.path, Self.prompt(spec.name),
                ])

            check(try String(contentsOf: answer, encoding: .utf8))
        }

        // Gemini CLI, which shares its MCP client with Antigravity, reads the workspace's settings once trusted.
        @Test(.enabled(if: clients.contains("gemini")), .timeLimit(.minutes(10)))
        func geminiCLISeesTheScreen() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine("contract-gemini", in: environment)
            defer { environment.stop(spec) }
            try allow(["gemini", "node"], on: spec.name, in: environment)
            let directory = try workspace(
                "contract-gemini", configuration: ".gemini/settings.json", ["mcpServers": ["osmates": server]])
            defer { try? FileManager.default.removeItem(at: directory) }

            let output = try IntegrationEnvironment.run(
                try program("gemini"),
                [
                    "--skip-trust", "--approval-mode", "yolo", "--allowed-mcp-server-names", "osmates",
                    "--output-format", "json", "-p", Self.prompt(spec.name),
                ], in: directory)

            check(try result(of: output, key: "response"))
        }

        @Test(.enabled(if: clients.contains("cursor")), .timeLimit(.minutes(10)))
        func cursorAgentSeesTheScreen() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine("contract-cursor", in: environment)
            defer { environment.stop(spec) }
            try allow(["cursor-agent", "node"], on: spec.name, in: environment)
            let directory = try workspace(
                "contract-cursor", configuration: ".cursor/mcp.json", ["mcpServers": ["osmates": server]])
            defer { try? FileManager.default.removeItem(at: directory) }

            let output = try IntegrationEnvironment.run(
                try program("cursor-agent"),
                [
                    "-p", "--trust", "--approve-mcps", "--force", "--output-format", "json", "--workspace",
                    directory.path, Self.prompt(spec.name),
                ], in: directory)

            check(try result(of: output))
        }

        // Hermes otherwise borrows and refreshes Claude Code's and Codex's logins, whose refresh tokens are single-use.
        func hermesHome(_ name: String) throws -> URL {
            let environment = try #require(environment)
            let home = environment.workDirectory.appending(path: name, directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: home)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            var configuration = "auth:\n  adopt_external_logins: false\n"
            let settings = [
                ("default", "OSMATES_CONTRACT_HERMES_MODEL"), ("provider", "OSMATES_CONTRACT_HERMES_PROVIDER"),
            ]
            let model = settings.compactMap { key, name in
                IntegrationEnvironment.setting(name).map { value in
                    let escaped = value.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"")
                    return "  \(key): \"\(escaped)\"\n"
                }
            }
            if !model.isEmpty {
                configuration += "model:\n" + model.joined()
            }
            let file = home.appending(path: "config.yaml")
            try Data(configuration.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return home
        }

        // Its own state folder keeps the home's gateway off the host lock of the person's Hermes.
        func inHermesHome(_ home: URL, _ program: String, _ arguments: [String]) throws
            -> IntegrationEnvironment.Finished
        {
            try IntegrationEnvironment.finished(
                URL(filePath: "/usr/bin/env"),
                ["HERMES_HOME=\(home.path)", "XDG_STATE_HOME=\(home.path)/state", program] + arguments, in: home)
        }

        // OSMates knows Hermes by the Python its launcher runs (hermes_cli/_launchers.py).
        func hermesPython() throws -> String {
            let launcher = try program("hermes")
            let text = try String(contentsOf: launcher, encoding: .utf8)
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            let shebang = try #require(lines.first.flatMap { $0.hasPrefix("#!") ? $0.dropFirst(2) : nil })
            let interpreter = firstWord(of: shebang.trimmingCharacters(in: .whitespaces))
            guard interpreter.hasSuffix("/sh") else { return interpreter }
            let exec = try #require(lines.first { $0.hasPrefix("exec ") })
            return firstWord(of: exec.dropFirst(5).trimmingCharacters(in: .whitespaces))
        }

        func firstWord(of text: String) -> String {
            guard let quote = text.first, quote == "\"" || quote == "'" else {
                return String(text.prefix { !$0.isWhitespace })
            }
            return String(text.dropFirst().prefix { $0 != quote })
        }

        // The SHA-256 and date of Claude Code's and Codex's credentials, which no Hermes run may read or refresh.
        func loginFiles() throws -> [String: String] {
            let home = FileManager.default.homeDirectoryForCurrentUser
            var files: [String: String] = [:]
            for path in [".codex/auth.json", ".claude/.credentials.json"] {
                let file = home.appending(path: path)
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
                files[path] = "\(SHA256.hash(data: try Data(contentsOf: file))) \(modified ?? .distantPast)"
            }
            return files
        }

        @Test(.enabled(if: clients.contains("hermes")), .timeLimit(.minutes(10)))
        func hermesReadsTheEntry() throws {
            let environment = try #require(environment)
            let logins = try loginFiles()
            let home = try hermesHome("contract-hermes-entry")
            defer {
                try? FileManager.default.removeItem(at: home)
                #expect((try? loginFiles()) == logins)
            }
            let hermes = try program("hermes").path
            let osmates = environment.cli.path

            let install = try inHermesHome(home, osmates, ["mcp", "install", "hermes"])
            #expect(install.worked, "\(install.output)\(install.errors)")
            let test = try inHermesHome(home, hermes, ["mcp", "test", "osmates"])
            #expect(test.status == 0, "\(test.output)\(test.errors)")
            #expect(test.output.contains("screen_capture"), "\(test.output)")
            let again = try inHermesHome(home, osmates, ["mcp", "install", "hermes"])
            #expect(again.output.contains("already registered"), "\(again.output)\(again.errors)")
            let uninstall = try inHermesHome(home, osmates, ["mcp", "uninstall", "hermes"])
            #expect(uninstall.worked, "\(uninstall.output)\(uninstall.errors)")
            let gone = try inHermesHome(home, hermes, ["mcp", "test", "osmates"])
            #expect(gone.status == 3, "\(gone.output)\(gone.errors)")
        }

        // No `auth.json`: a refresh would spend the person's own token.
        @Test(.enabled(if: clients.contains("hermes")), .timeLimit(.minutes(10)))
        func hermesSeesTheScreen() async throws {
            let environment = try #require(environment)
            let logins = try loginFiles()
            let spec = try await startMachine("contract-hermes", in: environment)
            defer { environment.stop(spec) }
            try environment.allowAgents(on: spec.name, scopes: [.observe], client: try hermesPython())
            let home = try hermesHome("contract-hermes")
            let hermes = try program("hermes").path
            defer {
                stopGateway(of: home, hermes: hermes)
                try? FileManager.default.removeItem(at: home)
                #expect((try? loginFiles()) == logins)
            }
            let install = try inHermesHome(home, environment.cli.path, ["mcp", "install", "hermes"])
            #expect(install.worked, "\(install.output)\(install.errors)")
            let registrar = ClientRegistrar(
                home: FileManager.default.homeDirectoryForCurrentUser, environment: ProcessInfo.processInfo.environment)
            let ownFile = try #require(registrar.client(withID: "hermes")?.configurationFiles.first)
            try FileManager.default.createSymbolicLink(
                at: home.appending(path: ".env"),
                withDestinationURL: ownFile.deletingLastPathComponent().appending(path: ".env"))

            let chat = try inHermesHome(
                home, hermes,
                [
                    "chat", "--oneshot", "--ignore-rules", "--toolsets", "mcp-osmates", "--format", "stream-json",
                    "-q", Self.prompt(spec.name),
                ])

            let events = chat.output.split(whereSeparator: \.isNewline).compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
            #expect(
                events.contains {
                    $0["type"] as? String == "tool_use" && $0["name"] as? String == "mcp__osmates__screen_capture"
                },
                "\(chat.output)\(chat.errors)")
            let result = try #require(events.last { $0["type"] as? String == "result" }, "\(chat.output)\(chat.errors)")
            check(try #require(result["text"] as? String))
        }

        func stopGateway(of home: URL, hermes: String) {
            let record = (try? Data(contentsOf: home.appending(path: "gateway.pid")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            _ = try? inHermesHome(home, hermes, ["gateway", "stop", "--yes"])
            guard let pid = (record?["pid"] as? NSNumber)?.int32Value else { return }
            let deadline = ContinuousClock.now + .seconds(30)
            while kill(pid, 0) == 0 || errno != ESRCH, ContinuousClock.now < deadline {
                usleep(200_000)
            }
            #expect(kill(pid, 0) == -1 && errno == ESRCH, "the gateway \(pid) still runs")
        }
    }
}
