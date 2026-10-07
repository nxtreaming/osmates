import CoreGraphics
import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

actor Client {
    private(set) var sent: [JSONValue] = []

    nonisolated func send(_ message: JSONValue) async {
        await record(message)
    }

    private func record(_ message: JSONValue) {
        sent.append(message)
    }

    func response(to id: Int) async throws -> JSONValue {
        for _ in 0..<500 {
            if let response = sent.first(where: { $0["id"] == .number(Double(id)) }) {
                return response
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TimedOut()
    }

    struct TimedOut: Error {}
}

struct Harness {
    let client = Client()
    let server: MCPServer

    init(service: any VirtualMachineService) {
        let client = client
        server = MCPServer(
            toolbox: VirtualMachineToolbox(service: service), name: "osmates", version: "1.0",
            instructions: "Test server.", send: { await client.send($0) })
    }

    func request(_ id: Int, _ method: String, _ params: JSONValue? = nil) async throws -> JSONValue {
        var message: JSONValue = ["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method)]
        if let params, case .object(var members) = message {
            members["params"] = params
            message = .object(members)
        }
        await server.receive(try JSONEncoder().encode(message))
        return try await client.response(to: id)
    }

    static let modernMeta: JSONValue = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": [:],
    ]

    func modern(_ id: Int, _ method: String, _ params: [String: JSONValue] = [:]) async throws -> JSONValue {
        var params = params
        params["_meta"] = Self.modernMeta
        return try await request(id, method, .object(params))
    }

    func callTool(_ name: String, _ arguments: JSONValue) async throws -> JSONValue {
        let response = try await modern(9, "tools/call", ["name": .string(name), "arguments": arguments])
        return try #require(response["result"])
    }
}

@Suite struct MCPProtocolTests {
    let harness = Harness(
        service: VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(), processIdentifier: 1,
            version: "1"))

    @Test func discoverListsBothEras() async throws {
        let result = try #require(try await harness.modern(1, "server/discover")["result"])

        #expect(result["supportedVersions"]?.arrayValue?.first == "2026-07-28")
        #expect(result["supportedVersions"]?.arrayValue?.contains("2025-06-18") == true)
        #expect(result["capabilities"]?["tools"] != nil)
        #expect(result["ttlMs"] == 0)
        #expect(result["resultType"] == "complete")
        #expect(result["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "osmates")
    }

    @Test func everyModernResultSaysItIsComplete() async throws {
        let tools = try await harness.modern(1, "tools/list")
        let call = try await harness.modern(2, "tools/call", ["name": "vm_list", "arguments": [:]])

        #expect(tools["result"]?["resultType"] == "complete")
        #expect(call["result"]?["resultType"] == "complete")
    }

    @Test func rejectsAModernRequestWithoutClientCapabilities() async throws {
        let response = try await harness.request(
            1, "tools/list", ["_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]])

        #expect(response["error"]?["code"] == -32602)
    }

    @Test func rejectsAnUnsupportedVersionWithTheSupportedOnes() async throws {
        let response = try await harness.request(
            2, "tools/list",
            [
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": "1900-01-01",
                    "io.modelcontextprotocol/clientCapabilities": [:],
                ]
            ])

        #expect(response["error"]?["code"] == -32022)
        #expect(response["error"]?["data"]?["requested"] == "1900-01-01")
        #expect(response["error"]?["data"]?["supported"]?.arrayValue?.contains("2026-07-28") == true)
    }

    @Test func rejectsARequestWithoutAVersionBeforeInitialize() async throws {
        let response = try await harness.request(3, "tools/list")

        #expect(response["error"]?["code"] == -32602)
    }

    @Test func servesALegacyClientAfterInitialize() async throws {
        let initialize = try await harness.request(
            1, "initialize",
            ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "codex", "version": "1"]])
        #expect(initialize["result"]?["protocolVersion"] == "2025-06-18")
        #expect(initialize["result"]?["serverInfo"]?["name"] == "osmates")

        let tools = try await harness.request(2, "tools/list")
        #expect(tools["result"]?["tools"]?.arrayValue?.count == 12)
        #expect(tools["result"]?["ttlMs"] == nil)
        #expect(tools["result"]?["resultType"] == nil)
        #expect(try await harness.request(3, "ping")["result"] == [:])
    }

    @Test func offersTheNewestLegacyVersionForAnUnknownOne() async throws {
        let initialize = try await harness.request(
            1, "initialize", ["protocolVersion": "2030-01-01", "capabilities": [:]])

        #expect(initialize["result"]?["protocolVersion"] == "2025-11-25")
    }

    @Test func marksReadOnlyTools() async throws {
        let tools = try #require(try await harness.modern(1, "tools/list")["result"]?["tools"]?.arrayValue)
        let readOnly = tools.filter { $0["annotations"]?["readOnlyHint"] == true }.compactMap {
            $0["name"]?.stringValue
        }

        #expect(Set(readOnly) == ["vm_list", "screen_capture", "vm_snapshots", "vm_read_file"])
        #expect(tools.allSatisfy { $0["inputSchema"]?["type"] == "object" })
    }

    @Test func reportsAnUnknownToolAsAProtocolError() async throws {
        let response = try await harness.modern(1, "tools/call", ["name": "format_disk", "arguments": [:]])

        #expect(response["error"]?["code"] == -32602)
    }

    @Test func reportsAnUnknownMethod() async throws {
        #expect(try await harness.modern(1, "resources/list")["error"]?["code"] == -32601)
    }

    @Test func finishAnswersEveryRequestStillRunning() async throws {
        for id in 1...5 {
            await harness.server.receive(
                try JSONEncoder().encode(
                    [
                        "jsonrpc": "2.0", "id": .number(Double(id)), "method": "tools/call",
                        "params": ["name": "vm_list", "arguments": [:], "_meta": Harness.modernMeta],
                    ] as JSONValue))
        }

        await harness.server.finish()

        #expect(await harness.client.sent.count == 5)
    }

    @Test func answersInvalidJSONWithAParseError() async throws {
        await harness.server.receive(Data("{not json".utf8))
        try await Task.sleep(for: .milliseconds(20))

        #expect(await harness.client.sent.first?["error"]?["code"] == -32700)
    }
}

@Suite struct VirtualMachineToolboxTests {
    let control: FakeMachineControl
    let supervisor = VirtualMachineSupervisor(
        networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(), processIdentifier: 1,
        version: "1")
    let harness: Harness

    init() throws {
        let guest = FakeGuestAgent { command in
            GuestCommandResult(
                exitCode: command.arguments.first == "false" ? 2 : 0,
                standardOutput: Data(command.arguments.joined(separator: " ").utf8),
                standardError: Data((command.user ?? "root").utf8))
        }
        control = FakeMachineControl(screenshot: try Self.png(width: 2048, height: 1536), guest: guest)
        harness = Harness(service: supervisor)
    }

    func startMachine() async throws {
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")),
            display: DisplaySpec(width: 1024, height: 768))
        spec.id = VirtualMachineID()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
    }

    @Test func listsMachinesWithTheirDisplays() async throws {
        try await startMachine()

        let result = try await harness.callTool("vm_list", [:])

        #expect(result["structuredContent"]?["machines"]?.arrayValue?.first?["display"]?["width"] == 1024)
    }

    @Test func clicksAtDisplayPixels() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "input_actions", ["vm": "alpine", "actions": [["action": "left_click", "coordinate": [100, 200]]]])

        #expect(result["isError"] == nil)
        #expect(control.performed == [.click(at: DisplayPoint(x: 100, y: 200), button: .left, count: 1)])
    }

    @Test(arguments: [
        (JSONValue.object(["coordinate_space": "screenshot", "screenshot_width": 512]), DisplayPoint(x: 200, y: 100)),
        (JSONValue.object(["coordinate_space": "normalized_1000"]), DisplayPoint(x: 102, y: 38)),
    ])
    func mapsOtherCoordinateSpaces(space: JSONValue, expected: DisplayPoint) async throws {
        try await startMachine()
        var arguments = try #require(space.objectValue)
        arguments["vm"] = "alpine"
        arguments["actions"] = [["action": "mouse_move", "coordinate": [100, 50]]]

        _ = try await harness.callTool("input_actions", .object(arguments))

        #expect(control.performed == [.move(to: expected)])
    }

    @Test func translatesKeysTextAndScrolling() async throws {
        try await startMachine()

        _ = try await harness.callTool(
            "input_actions",
            [
                "vm": "alpine",
                "actions": [
                    ["action": "key", "text": "ctrl+a return"], ["action": "type", "text": "hi"],
                    ["action": "scroll", "coordinate": [10, 10], "scroll_direction": "down", "scroll_amount": 2],
                    ["action": "double_click", "coordinate": [5, 5]],
                ],
            ])

        #expect(
            control.performed == [
                .press(Keystroke(.a, modifiers: [.control])), .press(Keystroke(.return)), .type("hi"),
                .scroll(at: DisplayPoint(x: 10, y: 10), deltaX: 0, deltaY: 2),
                .click(at: DisplayPoint(x: 5, y: 5), button: .left, count: 2),
            ])
    }

    @Test func stopsAtTheFirstFailingAction() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "input_actions",
            [
                "vm": "alpine",
                "actions": [
                    ["action": "type", "text": "ok"], ["action": "teleport"], ["action": "type", "text": "no"],
                ],
            ])

        #expect(result["isError"] == true)
        #expect(control.performed == [.type("ok")])
    }

    @Test func reportsInputOutsideTheDisplayAsAToolError() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "input_actions", ["vm": "alpine", "actions": [["action": "mouse_move", "coordinate": [5000, 10]]]])

        #expect(result["isError"] == true)
    }

    @Test func scalesScreenshotsAndReportsTheScale() async throws {
        try await startMachine()

        let result = try await harness.callTool("screen_capture", ["vm": "alpine", "max_long_edge": 1024])

        #expect(result["structuredContent"]?["width"] == 1024)
        #expect(result["structuredContent"]?["height"] == 768)
        #expect(result["structuredContent"]?["scale"] == 2)
        #expect(result["content"]?.arrayValue?.first?["mimeType"] == "image/jpeg")
    }

    @Test func namesTheRunningMachinesWhenOneIsMissing() async throws {
        try await startMachine()

        let result = try await harness.callTool("screen_capture", ["vm": "windows"])

        #expect(result["isError"] == true)
        #expect(result["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("alpine") == true)
    }

    @Test func runsAProgramAndReportsHowItEnded() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "vm_exec", ["vm": "alpine", "argv": ["false", "x"], "user": "dat", "timeout_seconds": 5])

        #expect(result["isError"] == nil)
        #expect(result["structuredContent"]?["exit_code"] == 2)
        #expect(result["structuredContent"]?["stdout"] == "false x")
        #expect(result["structuredContent"]?["stderr"] == "dat")
        #expect(result["structuredContent"]?["signal"] == .null)
        #expect(
            result["content"]?.arrayValue?.first?["text"]
                == "false exited with status 2.\nstdout:\nfalse x\nstderr:\ndat")
        #expect(control.guest.commands.first?.timeout == .seconds(5))
    }

    @Test func startsAMachineAndWaitsForItsAgent() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        let call = Task { try await harness.callTool("vm_start", ["name": "dev", "wait_for": "agent"]) }
        try await Task.sleep(for: .milliseconds(300))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        let result = try await call.value

        #expect(result["isError"] == nil)
        #expect(result["structuredContent"]?["guest"]?["addresses"]?.arrayValue?.first?["address"] == "192.168.64.2")
        #expect(
            result["content"]?.arrayValue?.first?["text"]
                == "dev is running. Its agent answers: Fake Linux, 192.168.64.2.")
    }

    @Test func writesGuestFiles() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "vm_write_file", ["vm": "alpine", "path": "/etc/motd", "content": "hello", "mode": "0600"])

        #expect(result["isError"] == nil)
        #expect(control.guest[file: "/etc/motd"] == Data("hello".utf8))
    }

    @Test func readsTextFiles() async throws {
        try await startMachine()
        control.guest[file: "/etc/motd"] = Data("hello".utf8)

        let result = try await harness.callTool("vm_read_file", ["vm": "alpine", "path": "/etc/motd"])

        #expect(result["structuredContent"]?["content"] == "hello")
        #expect(result["structuredContent"]?["encoding"] == "utf-8")
        #expect(result["structuredContent"]?["complete"] == true)
    }

    @Test func readsBinaryFilesAsBase64AndStopsAtTheLimit() async throws {
        try await startMachine()
        control.guest[file: "/bin/x"] = Data([0xFF, 0xFE, 0x00, 0x01])

        let read = try await harness.callTool("vm_read_file", ["vm": "alpine", "path": "/bin/x", "max_bytes": 3])

        #expect(read["structuredContent"]?["encoding"] == "base64")
        #expect(read["structuredContent"]?["content"] == .string(Data([0xFF, 0xFE, 0x00]).base64EncodedString()))
        #expect(read["structuredContent"]?["complete"] == false)
    }

    @Test func refusesAModeThatIsNotOctal() async throws {
        try await startMachine()

        let result = try await harness.callTool(
            "vm_write_file", ["vm": "alpine", "path": "/x", "content": "", "mode": "rwx"])

        #expect(result["isError"] == true)
        #expect(control.guest[file: "/x"] == nil)
    }

    static func png(width: Int, height: Int) throws -> Screenshot {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return Screenshot(png: data as Data, width: width, height: height)
    }
}
