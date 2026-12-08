import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// A stdio MCP server in an agent sandbox of a Debian 13 machine, started from the Mac as the guide registers it:
// `ssh <machine>.osmates -- <command>`. Its tools run as the guest account, see none of the Mac's files and reach only
// the sandbox's allowlist.
extension IntegrationTests {
    @Suite(.serialized) struct GuestMCPServer {
        let environment = IntegrationEnvironment.current

        static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(
            path: "Fixtures", directoryHint: .isDirectory)
        static let command = "sample-mcp-server"

        @Test(.timeLimit(.minutes(40))) func runsInASandboxOverSSH() async throws {
            let environment = try #require(environment)
            let suffix = UUID().uuidString.prefix(6).lowercased()
            let source = "mcp-src-\(suffix)"
            let name = "mcp-sbx-\(suffix)"
            defer {
                environment.remove(name)
                environment.remove(source)
            }
            try IntegrationEnvironment.run(
                environment.cli,
                [
                    "vm", "create", source, "--image", "debian-13", "--memory", "2G", "--disk", "8G", "--user",
                    "osmates",
                ], timeout: .seconds(2700))
            try environment.run(environment.cli, "vm", "start", source, "--wait", "agent")
            try environment.run(
                environment.cli, "vm", "copy", Self.fixtures.appending(path: "sample-mcp-server.py").path,
                "\(source):/tmp/sample-mcp-server.py")
            _ = try environment.guestOutput(
                source, "install", "-m", "755", "/tmp/sample-mcp-server.py", "/usr/local/bin/\(Self.command)")
            try await environment.stopsAndWaits(source)

            let cloned = try environment.run(environment.cli, "vm", "clone", source, name, "--preset", "agent-sandbox")
            #expect(cloned.contains("Agent sandbox"), "\(cloned)")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let egress = try JSONDecoder().decode(
                EgressStatus.self, from: Data(environment.run(environment.cli, "vm", "egress", name, "--json").utf8))
            #expect(egress.policy.mode == .allowlist && egress.run == .filtered, "\(egress)")

            // The Include in a configuration of the test's own, so that ~/.ssh is left alone.
            try FileManager.default.createDirectory(at: environment.workDirectory, withIntermediateDirectories: true)
            let configuration = environment.workDirectory.appending(path: "ssh-include-\(UUID().uuidString)")
            let editor = SSHConfigEditor(
                home: FileManager.default.homeDirectoryForCurrentUser,
                includedFile: SSHConfigEditor.defaultIncludedFile)
            try "\(editor.includeLine)\n".write(to: configuration, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: configuration) }
            let errors = environment.workDirectory.appending(path: "\(name)-ssh-errors.txt")
            defer {
                if let text = try? String(contentsOf: errors, encoding: .utf8) {
                    Attachment.record(text, named: "\(name)-ssh-errors.txt")
                }
                try? FileManager.default.removeItem(at: errors)
            }

            let client = try StdioMCPClient(
                URL(filePath: "/usr/bin/ssh"),
                ["-F", configuration.path, "-o", "BatchMode=yes", "\(name).osmates", "--", Self.command],
                errors: errors)
            var closed = false
            defer { if !closed { _ = client.close() } }
            let initialized = try client.request(
                "initialize",
                [
                    "protocolVersion": "2025-11-25", "capabilities": [String: Any](),
                    "clientInfo": ["name": "osmates-integration-tests", "version": "1.0.0"],
                ])
            #expect(initialized["protocolVersion"] as? String == "2025-11-25", "\(initialized)")
            try client.notify("notifications/initialized")
            let tools = (try client.request("tools/list", [:])["tools"] as? [[String: Any]] ?? [])
                .compactMap { $0["name"] as? String }
            #expect(Set(tools) == ["list_folder", "connect"])

            func call(_ tool: String, _ arguments: [String: Any]) throws -> (text: String, failed: Bool) {
                let result = try client.request("tools/call", ["name": tool, "arguments": arguments])
                return (MCPSession.text(of: result), result["isError"] as? Bool == true)
            }
            let own = try call("list_folder", ["path": "/home/osmates"])
            #expect(!own.failed && own.text.split(separator: "\n").contains(".ssh"), "\(own)")
            let root = try call("list_folder", ["path": "/root"])
            #expect(root.failed && root.text.contains("Permission denied"), "the guest account's rights: \(root)")

            // ssh just read a file in the work folder on the Mac; the server finds neither that folder nor the home.
            #expect(FileManager.default.fileExists(atPath: configuration.path(percentEncoded: false)))
            for folder in [FileManager.default.homeDirectoryForCurrentUser, environment.workDirectory] {
                let path = folder.path(percentEncoded: false)
                let read = try call("list_folder", ["path": path])
                #expect(read.failed && read.text.contains("No such file or directory"), "\(path): \(read)")
            }
            let mounts = try environment.guestOutput(
                name, "awk", "$3 == \"virtiofs\" || $3 == \"9p\" { print $2 }", "/proc/mounts")
            #expect(
                mounts.split(separator: "\n").allSatisfy { $0 == "/run/osmates/rosetta" },
                "no folder of the Mac is mounted: \(mounts)")

            let allowed = try call("connect", ["host": "github.com", "port": 443])
            #expect(!allowed.failed && allowed.text == "connected", "preset:github: \(allowed)")
            let refused = try call("connect", ["host": "example.org", "port": 443])
            #expect(refused.failed, "outside the allowlist: \(refused)")

            closed = true
            #expect(client.close() == 0, "the server and ssh end with the client's input")
        }
    }
}

// A stdio MCP client that starts a registered server's command and sends one request at a time, as Claude Code and
// Codex do. Used from one test at a time.
final class StdioMCPClient: @unchecked Sendable {
    static let answerTimeout = Duration.seconds(60)

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var nextID = 0

    init(_ executable: URL, _ arguments: [String], errors: URL) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        FileManager.default.createFile(atPath: errors.path(percentEncoded: false), contents: nil)
        process.standardError = try FileHandle(forWritingTo: errors)
        try process.run()
    }

    func request(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        nextID += 1
        try write(["jsonrpc": "2.0", "id": nextID, "method": method, "params": params])
        let message = try response(to: nextID, method)
        if let error = message["error"] {
            throw CommandFailure(command: method, output: "\(error)")
        }
        return try #require(message["result"] as? [String: Any], "\(message)")
    }

    func notify(_ method: String) throws {
        try write(["jsonrpc": "2.0", "method": method])
    }

    private func write(_ message: [String: Any]) throws {
        guard process.isRunning else { throw CommandFailure(command: "the MCP server", output: "has ended") }
        try input.fileHandleForWriting.write(
            contentsOf: JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
    }

    // A time limit cannot end a test that waits on a pipe, so a server that does not answer is ended.
    private func response(to id: Int, _ method: String) throws -> [String: Any] {
        let deadline = DispatchWorkItem { [process] in process.terminate() }
        DispatchQueue.global().asyncAfter(
            deadline: .now() + Double(Self.answerTimeout.components.seconds), execute: deadline)
        defer { deadline.cancel() }
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[..<newline])
                buffer = Data(buffer[(newline + 1)...])
                let message = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                if let message, message["id"] as? Int == id {
                    return message
                }
                continue
            }
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else {
                throw CommandFailure(command: "the MCP server", output: "ended without answering \(method)")
            }
            buffer.append(data)
        }
    }

    // The server ends at the end of its input, and ssh with it; one that does not is ended.
    func close() -> Int32 {
        try? input.fileHandleForWriting.close()
        let deadline = DispatchWorkItem { [process] in process.terminate() }
        DispatchQueue.global().asyncAfter(
            deadline: .now() + Double(Self.answerTimeout.components.seconds), execute: deadline)
        defer { deadline.cancel() }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
