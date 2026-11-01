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
    // The tool each request id calls; tasks/result reads as job_status does.
    private var tools: [Int: String] = [:]

    func asked(_ message: JSONValue) {
        guard let id = message["id"]?.intValue else { return }
        switch message["method"]?.stringValue {
        case "tools/call": tools[id] = message["params"]?["name"]?.stringValue
        case "tasks/result": tools[id] = "job_status"
        default: break
        }
    }

    nonisolated func send(_ message: JSONValue) async {
        await record(message)
    }

    private func record(_ message: JSONValue) {
        sent.append(message)
    }

    // A tool's result, of tools/call or tasks/result, is checked as every test reads it (ADR-0130).
    func response(to id: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws -> JSONValue {
        for _ in 0..<1000 {
            if let response = sent.first(where: { $0["id"] == .number(Double(id)) && $0["method"] == nil }) {
                if let result = response["result"], result["content"] != nil {
                    ToolResultCheck.check(result, tool: tools[id], sourceLocation: sourceLocation)
                }
                return response
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TimedOut()
    }

    func notifications(_ method: String) -> [JSONValue] {
        sent.filter { $0["method"]?.stringValue == method }
    }

    struct TimedOut: Error {}
}

struct Harness {
    let client = Client()
    let server: MCPServer
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue

    init(
        control: FakeMachineControl = FakeMachineControl(), recognizer: FakeTextRecognizer = FakeTextRecognizer(),
        profile: AgentProfile = .full, store: FakeMachineStore = FakeMachineStore(),
        images: FakeImageProvider = FakeImageProvider(), importer: FakeMachineImporter = FakeMachineImporter(),
        instructions: String = "Test server."
    ) {
        let client = client
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: store, images: images, importer: importer),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [99]), processIdentifier: 1,
            version: "1",
            timing: VirtualMachineSupervisor.Timing(
                workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)))
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        server = MCPServer(
            toolbox: VirtualMachineToolbox(
                service: supervisor, jobs: jobs, recognizer: recognizer, profile: profile, session: 99,
                openFile: { path in
                    HandedFile(
                        handle: try FileHandle(forReadingFrom: URL(filePath: path)),
                        name: URL(filePath: path).lastPathComponent)
                },
                openSource: { path in
                    HandedSource(
                        HandedFile(
                            handle: try FileHandle(forReadingFrom: URL(filePath: path)),
                            name: URL(filePath: path).lastPathComponent))
                }),
            name: "osmates", version: "1.0", instructions: instructions, send: { await client.send($0) })
    }

    func request(_ id: Int, _ method: String, _ params: JSONValue? = nil) async throws -> JSONValue {
        var message: JSONValue = ["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method)]
        if let params, case .object(var members) = message {
            members["params"] = params
            message = .object(members)
        }
        await client.asked(message)
        await server.receive(try JSONEncoder().encode(message))
        return try await client.response(to: id)
    }

    func notify(_ method: String, _ params: JSONValue) async throws {
        await server.receive(
            try JSONEncoder().encode(["jsonrpc": "2.0", "method": .string(method), "params": params] as JSONValue))
    }

    static let modernMeta: JSONValue = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": [:],
    ]

    static let tasksMeta: JSONValue = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": ["extensions": ["io.modelcontextprotocol/tasks": [:]]],
    ]

    func modern(_ id: Int, _ method: String, _ params: [String: JSONValue] = [:], meta: JSONValue = modernMeta)
        async throws -> JSONValue
    {
        var params = params
        params["_meta"] = meta
        return try await request(id, method, .object(params))
    }

    func callTool(_ name: String, _ arguments: JSONValue) async throws -> JSONValue {
        let response = try await modern(
            Int.random(in: 1000...1_000_000_000), "tools/call", ["name": .string(name), "arguments": arguments])
        return try #require(response["result"])
    }

    func initializeLegacy(_ version: String = "2025-11-25") async throws {
        _ = try await request(
            1, "initialize", ["protocolVersion": .string(version), "capabilities": [:], "clientInfo": ["name": "test"]])
    }
}

@Suite struct MCPProtocolTests {
    let harness = Harness()

    @Test func discoverListsBothErasAndTheTasksExtension() async throws {
        let result = try #require(try await harness.modern(1, "server/discover")["result"])

        #expect(result["supportedVersions"]?.arrayValue?.first == "2026-07-28")
        #expect(result["supportedVersions"]?.arrayValue?.contains("2025-06-18") == true)
        #expect(result["capabilities"]?["tools"] != nil)
        #expect(result["capabilities"]?["resources"]?["subscribe"] == true)
        #expect(result["capabilities"]?["extensions"]?["io.modelcontextprotocol/tasks"] != nil)
        #expect(result["ttlMs"] == 0)
        #expect(result["resultType"] == "complete")
        #expect(result["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "osmates")
    }

    @Test func everyModernResultSaysItIsComplete() async throws {
        let tools = try await harness.modern(1, "tools/list")
        let call = try await harness.modern(2, "tools/call", ["name": "vm_list", "arguments": [:]])

        #expect(tools["result"]?["resultType"] == "complete")
        #expect(tools["result"]?["cacheScope"] == "public")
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
        #expect(initialize["result"]?["capabilities"]?["tasks"] == nil, "tasks came with 2025-11-25")

        let tools = try await harness.request(2, "tools/list")
        #expect(tools["result"]?["tools"]?.arrayValue?.count == VirtualMachineToolbox.allTools.count)
        #expect(tools["result"]?["tools"]?.arrayValue?.allSatisfy { $0["execution"] == nil } == true)
        #expect(tools["result"]?["ttlMs"] == nil)
        #expect(tools["result"]?["resultType"] == nil)
        #expect(try await harness.request(3, "ping")["result"] == [:])
    }

    @Test func offersTheNewestLegacyVersionForAnUnknownOne() async throws {
        let initialize = try await harness.request(
            1, "initialize", ["protocolVersion": "2030-01-01", "capabilities": [:]])

        #expect(initialize["result"]?["protocolVersion"] == "2025-11-25")
    }

    @Test func reportsAnUnknownToolAsAProtocolError() async throws {
        let response = try await harness.modern(1, "tools/call", ["name": "format_disk", "arguments": [:]])

        #expect(response["error"]?["code"] == -32602)
    }

    @Test func reportsAnUnknownMethod() async throws {
        #expect(try await harness.modern(1, "prompts/list")["error"]?["code"] == -32601)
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

    // MARK: - Resources

    @Test func servesTheGuideAndMachineResources() async throws {
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        let list = try #require(try await harness.modern(1, "resources/list")["result"])
        let templates = try #require(try await harness.modern(2, "resources/templates/list")["result"])
        let guide = try #require(try await harness.modern(3, "resources/read", ["uri": "osmates://guide"])["result"])
        let info = try #require(try await harness.modern(4, "resources/read", ["uri": "osmates://dev/info"])["result"])
        let missing = try await harness.modern(5, "resources/read", ["uri": "osmates://nope/info"])

        #expect(
            list["resources"]?.arrayValue?.compactMap { $0["uri"]?.stringValue } == [
                "osmates://guide", "osmates://dev/info",
            ])
        #expect(list["ttlMs"] == 0)
        #expect(templates["resourceTemplates"]?.arrayValue?.count == 3)
        #expect(guide["contents"]?.arrayValue?.first?["mimeType"] == "text/markdown")
        #expect(info["contents"]?.arrayValue?.first?["text"]?.stringValue?.contains("\"name\" : \"dev\"") == true)
        #expect(missing["error"]?["code"] == -32602)
        #expect(missing["error"]?["data"]?["uri"] == "osmates://nope/info")
    }

    @Test func notifiesASubscriptionWhenAMachineChanges() async throws {
        let machine = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        await harness.server.receive(
            try JSONEncoder().encode(
                [
                    "jsonrpc": "2.0", "id": 7, "method": "subscriptions/listen",
                    "params": [
                        "_meta": Harness.modernMeta,
                        "notifications": ["resourceSubscriptions": ["osmates://dev/events"], "toolsListChanged": true],
                    ],
                ] as JSONValue))
        try await Task.sleep(for: .milliseconds(200))

        _ = try await harness.supervisor.startMachine(named: "dev")
        for _ in 0..<200 where await harness.client.notifications("notifications/resources/updated").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        let acknowledged = try #require(
            await harness.client.notifications("notifications/subscriptions/acknowledged").first)
        #expect(acknowledged["params"]?["_meta"]?["io.modelcontextprotocol/subscriptionId"] == 7)
        #expect(acknowledged["params"]?["notifications"]?["toolsListChanged"] == nil)
        let updated = try #require(await harness.client.notifications("notifications/resources/updated").first)
        #expect(updated["params"]?["uri"] == "osmates://dev/events")
        #expect(updated["params"]?["_meta"]?["io.modelcontextprotocol/subscriptionId"] == 7)
        _ = machine
        try await harness.notify("notifications/cancelled", ["requestId": 7])
        await harness.server.finish()
        #expect(await harness.client.sent.allSatisfy { $0["id"] != 7 || $0["method"] != nil }, "no response follows")
    }

    // MARK: - Progress and tasks

    func slowMachine() async throws {
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "slow", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    // Its worker never checks in, so starting it waits.
    @Test func answersWithAJobWhenAnOperationOutlastsTheWait() async throws {
        try await slowMachine()

        let result = try await harness.callTool("vm_start", ["name": "slow", "wait_seconds": 1])

        let text = try #require(result["content"]?.arrayValue?.first?["text"]?.stringValue)
        let job = try #require(result["structuredContent"]?["job"]?.stringValue)
        #expect(text.contains(job) && text.contains("job_status"))
        #expect(result["structuredContent"]?["state"] == "running")
    }

    @Test func sendsProgressOnlyForARequestThatAsks() async throws {
        try await slowMachine()

        _ = try await harness.modern(
            1, "tools/call", ["name": "vm_start", "arguments": ["name": "slow", "wait_seconds": 2]],
            meta: [
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": [:], "progressToken": "start-1",
            ])
        _ = try await harness.modern(2, "tools/call", ["name": "vm_list", "arguments": [:]])

        let progress = await harness.client.notifications("notifications/progress")
        #expect(!progress.isEmpty)
        #expect(progress.allSatisfy { $0["params"]?["progressToken"] == "start-1" })
        let values = progress.compactMap { $0["params"]?["progress"]?.numberValue }
        #expect(values == values.sorted() && Set(values).count == values.count, "progress only goes forward")
        // Nothing for the request after its response.
        let sent = await harness.client.sent
        let response = try #require(sent.firstIndex { $0["id"] == 1 && $0["method"] == nil })
        #expect(sent[response...].allSatisfy { $0["method"] != "notifications/progress" })
    }

    @Test func answersAClientThatTakesTasksWithATask() async throws {
        try await slowMachine()

        let created = try #require(
            try await harness.modern(
                1, "tools/call", ["name": "vm_start", "arguments": ["name": "slow"]], meta: Harness.tasksMeta)["result"]
        )
        #expect(created["resultType"] == "task")
        #expect(created["status"] == "working")
        #expect(created["ttlMs"] != nil && created["pollIntervalMs"] != nil && created["createdAt"] != nil)
        let id = try #require(created["taskId"]?.stringValue)

        let working = try #require(
            try await harness.modern(2, "tasks/get", ["taskId": .string(id)], meta: Harness.tasksMeta)["result"])
        #expect(working["resultType"] == "complete" && working["status"] == "working")
        _ = try await harness.modern(3, "tasks/cancel", ["taskId": .string(id)], meta: Harness.tasksMeta)
        var status: JSONValue?
        for _ in 0..<100 {
            status = try await harness.modern(4, "tasks/get", ["taskId": .string(id)], meta: Harness.tasksMeta)[
                "result"]?["status"]
            if status == "cancelled" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(status == "cancelled")
        let unknown = try await harness.modern(5, "tasks/get", ["taskId": "job-000000000000"], meta: Harness.tasksMeta)
        #expect(unknown["error"]?["code"] == -32602)
        let undeclared = try await harness.modern(6, "tasks/get", ["taskId": .string(id)])
        #expect(undeclared["error"]?["code"] == -32021)
    }

    @Test func servesTheTasksOf2025_11_25() async throws {
        try await harness.initializeLegacy()
        try await slowMachine()
        let tools = try await harness.request(2, "tools/list")
        let start = tools["result"]?["tools"]?.arrayValue?.first { $0["name"] == "vm_start" }
        #expect(start?["execution"]?["taskSupport"] == "optional")

        let created = try #require(
            try await harness.request(
                3, "tools/call", ["name": "vm_start", "arguments": ["name": "slow"], "task": ["ttl": 60000]])["result"])
        let id = try #require(created["task"]?["taskId"]?.stringValue)
        #expect(created["task"]?["status"] == "working" && created["task"]?["pollInterval"] != nil)

        let listed = try await harness.request(4, "tasks/list")
        #expect(listed["result"]?["tasks"]?.arrayValue?.contains { $0["taskId"]?.stringValue == id } == true)
        let cancelled = try await harness.request(5, "tasks/cancel", ["taskId": .string(id)])
        #expect(cancelled["result"]?["taskId"]?.stringValue == id)
        let result = try await harness.request(6, "tasks/result", ["taskId": .string(id)])
        #expect(result["result"]?["isError"] == true)
        #expect(result["result"]?["_meta"]?["io.modelcontextprotocol/related-task"]?["taskId"]?.stringValue == id)
        let forbidden = try await harness.request(
            7, "tools/call", ["name": "vm_list", "arguments": [:], "task": ["ttl": 1]])
        #expect(forbidden["error"]?["code"] == -32601)
    }
}

extension JSONValue {
    var numberValue: Double? {
        if case .number(let value) = self { value } else { nil }
    }
}
