import Foundation
import OSMatesDomain
import Testing

// AG-01, AG-18: real MCP clients, headless, against a machine that shows the test pattern. A client passes when its
// model reads the yellow square's colour and place from screen_capture's image alone, which Codex drops when a result
// also has structured content (openai/codex#10334). They call models, so they run only for the clients
// OSMATES_CONTRACT_CLIENTS names, such as "claude,codex,gemini,cursor"; `make contract` runs them.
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
    }
}
