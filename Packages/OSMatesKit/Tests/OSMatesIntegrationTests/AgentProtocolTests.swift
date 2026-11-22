import Foundation
import OSMatesDomain
import Testing

// Decision: ADR-0012.
extension IntegrationTests {
    @Suite struct AgentProtocol {
        static var modernMeta: [String: Any] {
            [
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": [String: Any](),
            ]
        }

        let environment = IntegrationEnvironment.current

        // Closes stdin after the messages, as a client does when its session ends. The test runner is allowed on the
        // machine first, as the person would allow it (ADR-0077).
        func exchange(_ messages: [[String: Any]], on machine: String, in environment: IntegrationEnvironment) throws
            -> [Int: [String: Any]]
        {
            try environment.allowAgents(on: machine)
            let process = Process()
            process.executableURL = environment.cli
            process.arguments = ["mcp"]
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            let errors = environment.workDirectory.appending(path: "mcp-\(UUID().uuidString.prefix(8)).err")
            FileManager.default.createFile(atPath: errors.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: errors) }
            process.standardError = try FileHandle(forWritingTo: errors)
            try process.run()
            for message in messages {
                input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
            }
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            Attachment.record(data, named: "\(machine)-mcp-output.jsonl")
            Attachment.record((try? Data(contentsOf: errors)) ?? Data(), named: "\(machine)-mcp-errors.txt")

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
            // The Mac's frames can trail what the guest drew; the pattern is whole once none comes.
            try environment.run(
                environment.cli, "vm", "wait", machine.spec.name, "--until", "stable", "--quiet", "1000", "--timeout",
                "20")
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
                ], on: spec.name, in: environment)

            let discover = try #require(responses[1]?["result"] as? [String: Any])
            #expect((discover["supportedVersions"] as? [String])?.contains("2025-06-18") == true)
            let tools = try #require(responses[2]?["result"] as? [String: Any])
            #expect(tools["resultType"] as? String == "complete")
            let names = Set(((tools["tools"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String })
            #expect(
                names.isSuperset(of: ["vm_exec", "job_status", "screen_text", "screen_wait", "type_text", "vm_run"]))

            let capture = try #require(responses[3]?["result"] as? [String: Any])
            let content = try #require(capture["content"] as? [[String: Any]])
            let encoded = try #require(content.first { $0["type"] as? String == "image" }?["data"] as? String)
            let png = try #require(Data(base64Encoded: encoded))
            let image = try TestPattern.image(fromPNG: png)
            #expect(image.width == 512 && image.height == 384)
            let square = try TestPattern.yellowSquare(in: image)
            let isInPlace = square.map { abs($0.minX - 100) <= 1 && abs($0.minY - 50) <= 1 } == true
            if !isInPlace {
                Attachment.record(png, named: "\(spec.name)-capture.png")
            }
            #expect(isInPlace, "Square at \(String(describing: square))")
            // Codex drops images that come with structured content, so the scale is in the text.
            #expect(capture["structuredContent"] == nil)
            let caption = content.compactMap { $0["text"] as? String }.joined()
            #expect(caption.contains("display pixels per screenshot pixel: 2") && caption.contains("frame_id"))

            let input = try #require(responses[4]?["result"] as? [String: Any])
            #expect(input["isError"] == nil)
            let report = ((input["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
            #expect(report.contains("Verified: The screen changed"), "\(report)")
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
                ], on: spec.name, in: environment)

            #expect((responses[1]?["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
            let list = try #require(
                responses[2]?["result"] as? [String: Any], "vm_list's reply: \(String(describing: responses[2]))")
            let machines = try #require((list["structuredContent"] as? [String: Any])?["machines"] as? [[String: Any]])
            #expect(machines.contains { $0["name"] as? String == spec.name })
        }
    }
}
