import Foundation
import OSMatesDomain
import Testing

/// Spike S5: `osmates mcp` serves agents both MCP eras over stdio, and the tools see and drive a real machine.
/// Report: docs/spikes/2026-10-07-s5-mcp.md.
extension IntegrationTests {
    @Suite struct AgentProtocol {
        static var modernMeta: [String: Any] {
            [
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": [String: Any](),
            ]
        }

        let environment = IntegrationEnvironment.current

        /// Runs `osmates mcp`, sends `messages`, closes its input as a client does at the end of a session, and
        /// returns the responses by request id.
        func exchange(_ messages: [[String: Any]], in environment: IntegrationEnvironment) throws -> [Int: [String:
            Any]]
        {
            let process = Process()
            process.executableURL = environment.cli
            process.arguments = ["mcp"]
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            for message in messages {
                input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
            }
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            var responses: [Int: [String: Any]] = [:]
            for line in data.split(separator: UInt8(ascii: "\n")) {
                let message = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
                if let id = message["id"] as? Int { responses[id] = message }
            }
            return responses
        }

        func modernCall(_ id: Int, _ tool: String, _ arguments: [String: Any]) -> [String: Any] {
            [
                "jsonrpc": "2.0", "id": id, "method": "tools/call",
                "params": ["name": tool, "arguments": arguments, "_meta": Self.modernMeta],
            ]
        }

        func startMachine(named name: String, in environment: IntegrationEnvironment) async throws -> VirtualMachineSpec
        {
            let machine = try environment.makeMachine(named: name, display: DisplaySpec(width: 1024, height: 768))
            try environment.start(machine)
            _ = try #require(
                try await environment.waitForConsole(machine.spec, containing: "OSMATES-TEST-GUEST input-device event1")
            )
            try await Task.sleep(for: .seconds(2))
            return machine.spec
        }

        @Test func aModernClientSeesAndDrivesAMachine() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "s5-modern", in: environment)
            defer { environment.stop(spec) }
            let consoleBefore = environment.console(of: spec).count

            let responses = try exchange(
                [
                    ["jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": ["_meta": Self.modernMeta]],
                    ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": ["_meta": Self.modernMeta]],
                    modernCall(3, "screen_capture", ["vm": spec.name, "max_long_edge": 512, "format": "png"]),
                    modernCall(
                        4, "input_actions",
                        [
                            "vm": spec.name,
                            "actions": [["action": "type", "text": "mcp"], ["action": "key", "text": "return"]],
                        ]),
                ], in: environment)

            let discover = try #require(responses[1]?["result"] as? [String: Any])
            #expect((discover["supportedVersions"] as? [String])?.contains("2025-06-18") == true)
            let tools = try #require(responses[2]?["result"] as? [String: Any])
            #expect(tools["resultType"] as? String == "complete")
            #expect((tools["tools"] as? [[String: Any]])?.count == 9)

            let capture = try #require(responses[3]?["result"] as? [String: Any])
            let content = try #require(capture["content"] as? [[String: Any]])
            let encoded = try #require(content.first { $0["type"] as? String == "image" }?["data"] as? String)
            let image = try TestPattern.image(fromPNG: try #require(Data(base64Encoded: encoded)))
            #expect(image.width == 512 && image.height == 384)
            let square = try #require(try TestPattern.yellowSquare(in: image))
            #expect(abs(square.minX - 100) <= 1 && abs(square.minY - 50) <= 1, "Square at \(square)")
            #expect((capture["structuredContent"] as? [String: Any])?["scale"] as? Double == 2)

            let input = try #require(responses[4]?["result"] as? [String: Any])
            #expect(input["isError"] == nil)
            try await Task.sleep(for: .seconds(2))
            let pressed = environment.console(of: spec).dropFirst(consoleBefore).split(separator: "\n")
                .filter { $0.contains("EV_KEY") && $0.hasSuffix("value 1") }
                .compactMap { $0.split(separator: "(").dropFirst(2).first?.split(separator: ")").first }
            #expect(pressed == ["KEY_M", "KEY_C", "KEY_P", "KEY_ENTER"])
        }

        @Test func aLegacyClientGetsTheSameTools() async throws {
            let environment = try #require(environment)
            let spec = try await startMachine(named: "s5-legacy", in: environment)
            defer { environment.stop(spec) }

            let responses = try exchange(
                [
                    [
                        "jsonrpc": "2.0", "id": 1, "method": "initialize",
                        "params": [
                            "protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                            "clientInfo": ["name": "integration-test", "version": "1"],
                        ],
                    ],
                    ["jsonrpc": "2.0", "method": "notifications/initialized"],
                    [
                        "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                        "params": ["name": "vm_list", "arguments": [String: Any]()],
                    ],
                ], in: environment)

            #expect((responses[1]?["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
            let list = try #require(responses[2]?["result"] as? [String: Any])
            let machines = try #require((list["structuredContent"] as? [String: Any])?["machines"] as? [[String: Any]])
            #expect(machines.contains { $0["name"] as? String == spec.name })
        }
    }
}
