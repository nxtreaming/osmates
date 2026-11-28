import CoreGraphics
import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesMCP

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
        // Up to 30 seconds, so that a loaded host passes too.
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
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
        instructions: String = "Test server.",
        openFile: @escaping @Sendable (String) throws -> HandedFile = Harness.openFile,
        openSource: @escaping @Sendable (String) throws -> HandedSource = { HandedSource(try Harness.openFile($0)) },
        holdClock: any Clock<Duration> = ContinuousClock(), wrap: (any MCPToolbox) -> any MCPToolbox = { $0 },
        credentials: CredentialLibrary? = nil, edition: (any EditionSource)? = nil,
        policy: (any ManagedPolicySource)? = nil, host: HostCapacity = .fake,
        limits: MCPServer.Limits = MCPServer.Limits()
    ) {
        let client = client
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: store, images: images, host: host, importer: importer),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [99]), processIdentifier: 1,
            version: "1",
            timing: VirtualMachineSupervisor.Timing(
                workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)),
            credentials: credentials)
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        var toolbox = VirtualMachineToolbox(
            service: supervisor, jobs: jobs, recognizer: recognizer, profile: profile, openFile: openFile,
            openSource: openSource)
        toolbox.holdClock = holdClock
        server = MCPServer(
            toolbox: wrap(toolbox), name: "osmates", version: "1.0", instructions: instructions, edition: edition,
            policy: policy, limits: limits, send: { await client.send($0) })
    }

    static let openFile: @Sendable (String) throws -> HandedFile = { path in
        HandedFile(
            handle: try FileHandle(forReadingFrom: URL(filePath: path)), name: URL(filePath: path).lastPathComponent)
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

@Suite(.timeLimit(.minutes(1))) struct MCPProtocolTests {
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
        #expect(call["result"]?["resultType"] == "complete")
    }

    // MCP 2026-07-28 caching, Choosing a Cache Scope: per-user reads and filtered lists are private.
    @Test func cachesForEveryoneOnlyWhatIsTheSameForEveryone() async throws {
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let scopes: [(String, [String: JSONValue], JSONValue)] = [
            ("server/discover", [:], "public"), ("resources/templates/list", [:], "public"),
            ("resources/read", ["uri": "osmates://guide"], "public"), ("tools/list", [:], "private"),
            ("resources/list", [:], "private"), ("resources/read", ["uri": "osmates://dev/info"], "private"),
            ("resources/read", ["uri": "osmates://dev/events"], "private"),
        ]
        for (index, (method, params, scope)) in scopes.enumerated() {
            let result = try #require(try await harness.modern(index + 1, method, params)["result"], "\(method)")
            #expect(result["cacheScope"] == scope && result["ttlMs"] == 0, "\(method) \(params)")
        }
        for profile in AgentProfile.allCases {
            let listed = try await Harness(profile: profile).modern(1, "tools/list")
            #expect(listed["result"]?["cacheScope"] == "private", "\(profile.rawValue)")
        }
        let call = try await harness.modern(20, "tools/call", ["name": "vm_list", "arguments": [:]])
        let result = try #require(call["result"])
        #expect(result["cacheScope"] == nil && result["ttlMs"] == nil)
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

    // A client may send its next requests before initialize's reply, which waits for the edition (ADR-0164): they
    // take the version initialize agreed, as the lines come.
    @Test func aRequestRightAfterInitializeTakesItsVersion() async throws {
        let edition = FakeEditionSource(.free(.account, lapse: .unreadable))
        edition.hold()
        let harness = Harness(instructions: VirtualMachineToolbox.instructions, edition: edition)
        let lines: [JSONValue] = [
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "test"]],
            ],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "vm_list", "arguments": [:]]],
        ]
        for line in lines {
            await harness.client.asked(line)
            await harness.server.receive(try JSONEncoder().encode(line))
        }

        let list = try await harness.client.response(to: 2)
        #expect(list["result"]?["structuredContent"]?["machines"]?.arrayValue?.isEmpty == true, "\(list)")
        #expect(await !harness.client.sent.contains { $0["id"] == 1 }, "initialize's reply still waits")
        edition.release()
        let initialized = try await harness.client.response(to: 1)
        #expect(initialized["result"]?["protocolVersion"] == "2025-06-18")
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

    // No task of OSMates asks for input, so no key is outstanding and every response is ignored.
    @Test func acknowledgesATaskUpdateAndIgnoresResponsesToNothingAsked() async throws {
        try await slowMachine()
        let created = try #require(
            try await harness.modern(
                1, "tools/call", ["name": "vm_start", "arguments": ["name": "slow"]], meta: Harness.tasksMeta)["result"]
        )
        let id = try #require(created["taskId"]?.stringValue)

        let responses: JSONValue = ["approval": ["action": "accept"], "never-asked": ["action": "decline"]]
        let updated = try await harness.modern(
            2, "tasks/update", ["taskId": .string(id), "inputResponses": responses], meta: Harness.tasksMeta)
        let acknowledged = try #require(updated["result"], "\(updated)")
        #expect(acknowledged.objectValue.map { Set($0.keys) } == ["resultType", "_meta"])
        #expect(acknowledged["resultType"] == "complete")
        let working = try await harness.modern(3, "tasks/get", ["taskId": .string(id)], meta: Harness.tasksMeta)
        #expect(working["result"]?["status"] == "working")

        let unknown = try await harness.modern(
            4, "tasks/update", ["taskId": "job-000000000000", "inputResponses": [:]], meta: Harness.tasksMeta)
        #expect(unknown["error"]?["code"] == -32602)
        let unanswered = try await harness.modern(5, "tasks/update", ["taskId": .string(id)], meta: Harness.tasksMeta)
        #expect(unanswered["error"]?["code"] == -32602)
        let undeclared = try await harness.modern(6, "tasks/update", ["taskId": .string(id), "inputResponses": [:]])
        #expect(undeclared["error"]?["code"] == -32021)
        // 2025-11-25's methods are not the extension's, whether or not the client declares it.
        let task: [String: JSONValue] = ["taskId": .string(id)]
        let legacy: [(String, [String: JSONValue], JSONValue)] = [
            ("tasks/list", [:], Harness.tasksMeta), ("tasks/list", [:], Harness.modernMeta),
            ("tasks/result", task, Harness.tasksMeta), ("tasks/result", task, Harness.modernMeta),
        ]
        for (index, (method, params, meta)) in legacy.enumerated() {
            let answered = try await harness.modern(7 + index, method, params, meta: meta)
            #expect(answered["error"]?["code"] == -32601, "\(method) \(meta)")
        }
        _ = try await harness.modern(11, "tasks/cancel", task, meta: Harness.tasksMeta)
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
        let update = try await harness.request(8, "tasks/update", ["taskId": .string(id), "inputResponses": [:]])
        #expect(update["error"]?["code"] == -32601, "tasks/update is the extension's")
    }
}

extension JSONValue {
    var numberValue: Double? {
        if case .number(let value) = self { value } else { nil }
    }
}

// A toolbox whose calls wait to be cancelled, and say how each ended; a cancelled call ends once the toolbox is
// released, which it is from the start unless it holds them.
final class HeldToolbox: MCPToolbox {
    private let ended = Mutex<[String]>([])
    private let started = Mutex(0)
    private let gate: Mutex<(released: Bool, waiting: [CheckedContinuation<Void, Never>])>

    init(holdingCancelled: Bool = false) {
        gate = Mutex((released: !holdingCancelled, waiting: []))
    }

    var endings: [String] { ended.withLock { $0 } }
    var calls: Int { started.withLock { $0 } }

    let tools = [
        MCPTool(name: "held", title: "held", description: "held", inputSchema: ["type": "object"], annotations: [:])
    ]

    func release() {
        let waiting = gate.withLock { gate in
            gate.released = true
            let waiting = gate.waiting
            gate.waiting = []
            return waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPToolOutcome {
        started.withLock { $0 += 1 }
        do {
            try await Task.sleep(for: .seconds(60))
            ended.withLock { $0.append("done") }
        } catch {
            ended.withLock { $0.append("cancelled") }
            await withCheckedContinuation { continuation in
                let released = gate.withLock { gate in
                    if !gate.released {
                        gate.waiting.append(continuation)
                    }
                    return gate.released
                }
                if released {
                    continuation.resume()
                }
            }
        }
        return .result(MCPToolResult(content: [.text("held")]))
    }

    func task(_ id: String) async -> MCPTask? { nil }
    func cancelTask(_ id: String) async -> MCPTask? { nil }
    func tasks() async -> [MCPTask] { [] }
    var resourceTemplates: [MCPResourceTemplate] { [] }
    func resources() async -> [MCPResource] { [] }

    func readResource(_ uri: String) async throws -> [MCPResourceContents] {
        throw MCPResourceNotFound(uri: uri)
    }

    func changes(of uris: [String]) -> AsyncStream<String> {
        AsyncStream { $0.finish() }
    }

    func cacheScope(of result: MCPCacheable) -> MCPCacheScope { .public }
}

// MCP 2025-11-25: an id is never reused in a session, so a request under a running one's id is refused (ADR-0012).
@Suite(.timeLimit(.minutes(1))) struct MCPRequestIDTests {
    static let call = Data(
        #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"held","arguments":{}}}"#.utf8)
    static let cancel = Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}}"#.utf8)

    static func initialized(_ toolbox: HeldToolbox) async throws -> (MCPServer, Client) {
        let client = Client()
        let server = MCPServer(
            toolbox: toolbox, name: "osmates", version: "1.0", instructions: "Test server.",
            send: { await client.send($0) })
        await server.receive(
            Data(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"c"}}}"#
                    .utf8))
        await server.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        _ = try await client.response(to: 1)
        return (server, client)
    }

    @Test func refusesARequestWhoseIDIsStillRunning() async throws {
        let toolbox = HeldToolbox()
        let (server, client) = try await Self.initialized(toolbox)
        await server.receive(Self.call)
        for _ in 0..<200 where toolbox.calls == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await server.receive(Self.call)
        let refused = try await client.response(to: 7)
        #expect(refused["error"]?["code"] == -32600)
        #expect(refused["error"]?["message"] == "Request 7 is still running; each request needs an id of its own.")
        #expect(toolbox.calls == 1)

        await server.receive(Self.cancel)
        for _ in 0..<200 where toolbox.endings.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(toolbox.endings == ["cancelled"])
        await server.finish()
        #expect(await client.sent.filter { $0["id"] == 7 }.count == 1)
    }

    // A cancelled call keeps its id until it ends; the first call's end then cannot drop a second call's place.
    @Test func refusesARequestWhoseCancelledCallHasNotEnded() async throws {
        let toolbox = HeldToolbox(holdingCancelled: true)
        let (server, client) = try await Self.initialized(toolbox)
        await server.receive(Self.call)
        for _ in 0..<200 where toolbox.calls == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await server.receive(Self.cancel)
        for _ in 0..<200 where toolbox.endings.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        await server.receive(Self.call)
        let refused = try await client.response(to: 7)
        #expect(refused["error"]?["code"] == -32600)
        #expect(toolbox.calls == 1)

        toolbox.release()
        for _ in 0..<200 where toolbox.calls == 1 {
            await server.receive(Self.call)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(toolbox.calls == 2, "the id is free once the cancelled call ended")
        let answered = await client.sent.filter { $0["id"] == 7 }.count
        await server.receive(Self.call)
        #expect(await client.sent.filter { $0["id"] == 7 }.count == answered + 1)
        #expect(toolbox.calls == 2)

        await server.receive(Self.cancel)
        for _ in 0..<200 where toolbox.endings.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(toolbox.endings == ["cancelled", "cancelled"], "the cancel reached the second call")
        await server.finish()
        #expect(await client.sent.filter { $0["id"] == 7 }.allSatisfy { $0["error"]?["code"] == -32600 })
    }
}
