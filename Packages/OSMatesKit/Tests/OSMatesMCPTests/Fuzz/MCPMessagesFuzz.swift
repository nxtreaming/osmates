import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization

@testable import OSMatesMCP

// An MCP client's lines as `osmates mcp` reads them, each input against a fresh supervisor with fakes whose openers
// never open a path of the Mac. Every answer is JSON-RPC 2.0 to an id the input sent, or null for a line that is no
// request; no id gets more answers than requests used it; and a tool's result holds to its schema. Each input ends at
// its own barrier: what still waits is cancelled, the jobs too, and the input waits for every toolbox call and job to
// end, so a wait that ignores cancellation runs into the watchdog (ADR-0012, ADR-0103).
enum MCPMessagesFuzz {
    // What of the toolbox runs now: calls, task reads and resource reads, which finish() does not wait for once
    // cancelled.
    final class CountingToolbox: MCPToolbox {
        let inner: any MCPToolbox
        private let running = Mutex(0)

        init(_ inner: any MCPToolbox) {
            self.inner = inner
        }

        var inFlight: Int { running.withLock { $0 } }

        private func counted<T>(_ body: () async throws -> T) async rethrows -> T {
            running.withLock { $0 += 1 }
            defer { running.withLock { $0 -= 1 } }
            return try await body()
        }

        var tools: [MCPTool] { inner.tools }

        func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPToolOutcome {
            await counted { await inner.call(name, arguments: arguments, context: context) }
        }

        func task(_ id: String) async -> MCPTask? { await counted { await inner.task(id) } }
        func cancelTask(_ id: String) async -> MCPTask? { await counted { await inner.cancelTask(id) } }
        func tasks() async -> [MCPTask] { await counted { await inner.tasks() } }
        var resourceTemplates: [MCPResourceTemplate] { inner.resourceTemplates }
        func resources() async -> [MCPResource] { await counted { await inner.resources() } }

        func readResource(_ uri: String) async throws -> [MCPResourceContents] {
            try await counted { try await inner.readResource(uri) }
        }

        func changes(of uris: [String]) -> AsyncStream<String> { inner.changes(of: uris) }
        func cacheScope(of result: MCPCacheable) -> MCPCacheScope { inner.cacheScope(of: result) }
        var skills: [MCPSkill] { inner.skills }
    }

    struct NoMacPaths: Error {}

    static let tools = Set(VirtualMachineToolbox.allTools.map(\.name))

    static let target = FuzzTarget(
        name: "mcp-messages", maximumSize: 8192,
        tokens: ([
            #""jsonrpc":"2.0""#, #""id":"#, #""method":"#, #""params":"#, #""arguments":"#, #""name":"#,
            "initialize", "notifications/initialized", "notifications/cancelled", "tools/list", "tools/call",
            "ping", "server/discover", "resources/list", "resources/read", "resources/subscribe",
            "subscriptions/listen", "tasks/get", "tasks/cancel", "tasks/result", "skills/list", "skills/get",
            "skill://osmates/SKILL.md", "io.modelcontextprotocol/skills", #""requestId":"#,
            #""wait_seconds":"#, #""timeout_seconds":"#, #""_meta":"#, "io.modelcontextprotocol/protocolVersion",
            "2026-07-28", "2025-11-25", "2025-06-18", "osmates://", "\n",
        ] + tools.sorted()).map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let input = Array(bytes)
        let done = DispatchSemaphore(value: 0)
        Task {
            await run(input)
            done.signal()
        }
        done.wait()
    }

    static func run(_ bytes: [UInt8]) async {
        let counting = Mutex<CountingToolbox?>(nil)
        let harness = Harness(
            openFile: { _ in throw NoMacPaths() }, openSource: { _ in throw NoMacPaths() },
            wrap: { inner in
                let toolbox = CountingToolbox(inner)
                counting.withLock { $0 = toolbox }
                return toolbox
            })
        guard let toolbox = counting.withLock({ $0 }) else { fatalError("mcp-messages: no toolbox") }
        var requests: [JSONValue: Int] = [:]
        var called: [JSONValue: Set<String>] = [:]
        var initializing: Set<JSONValue> = []
        for line in bytes.split(separator: 0x0A) {
            let data = Data(line)
            if let message = try? JSONRPCMessage(parsing: data), let method = message.method, let id = message.id {
                requests[id, default: 0] += 1
                if method == "initialize" {
                    initializing.insert(id)
                }
                if method == "tools/call", let name = message.params?["name"]?.stringValue {
                    called[id, default: []].insert(name)
                }
            }
            await harness.server.receive(data)
        }
        // An id is answered once it has as many answers as requests used it.
        let deadline = ContinuousClock.now + .seconds(1)
        var answers: [JSONValue: Int] = [:]
        while ContinuousClock.now < deadline {
            answers = await harness.client.sent.filter { $0["method"] == nil }.compactMap { $0["id"] }
                .reduce(into: [:]) { $0[$1, default: 0] += 1 }
            if requests.allSatisfy({ answers[$0.key, default: 0] >= $0.value }) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        for (id, count) in requests where answers[id, default: 0] < count && !initializing.contains(id) {
            await harness.server.receive(
                (try? JSONEncoder().encode(
                    ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": id]] as JSONValue))
                    ?? Data())
        }
        for job in (try? await harness.jobs.jobs()) ?? [] where job.state == .running {
            try? await harness.jobs.cancelJob(job.id)
        }
        await harness.server.finish()
        while true {
            let jobs = (try? await harness.jobs.jobs()) ?? []
            if toolbox.inFlight == 0, !jobs.contains(where: { $0.state == .running }) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        check(await harness.client.sent, requests: requests, called: called)
    }

    static func check(_ sent: [JSONValue], requests: [JSONValue: Int], called: [JSONValue: Set<String>]) {
        var answers: [JSONValue: Int] = [:]
        for message in sent where message["method"] == nil {
            guard message["jsonrpc"] == "2.0", let id = message["id"] else {
                fatalError("mcp-messages: an answer that is not JSON-RPC 2.0 with an id")
            }
            if id == .null {
                guard let code = message["error"]?["code"]?.intValue, code == -32700 || code == -32600 else {
                    fatalError("mcp-messages: an answer to no request that is no parse error")
                }
                continue
            }
            answers[id, default: 0] += 1
            guard answers[id, default: 0] <= requests[id, default: 0] else {
                fatalError("mcp-messages: more answers to an id than requests used it")
            }
            guard let result = message["result"], result["content"] != nil, let names = called[id] else { continue }
            let hasImage = result["content"]?.arrayValue?.contains { $0["type"] == "image" } ?? false
            let fits = names.contains { name in
                ToolResultCheck.problems(
                    structured: result["structuredContent"], isError: result["isError"] == true, hasImage: hasImage,
                    tool: tools.contains(name) ? name : nil
                ).isEmpty
            }
            guard fits else { fatalError("mcp-messages: a tool's result out of its schema") }
        }
    }

    static let png =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=="

    static let initialize =
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fuzz"}}}"#
    static let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
    static let meta =
        #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#

    static func call(_ id: Int, _ tool: String, _ arguments: String) -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(arguments)}}"#
    }

    static func session(_ lines: [String]) -> [UInt8] {
        Array(([initialize, initialized] + lines).joined(separator: "\n").utf8)
    }

    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("initialize-legacy", session([#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#])),
            FuzzSeed(
                "modern",
                Array(
                    [
                        #"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{\#(meta)}}"#,
                        #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{\#(meta)}}"#,
                    ].joined(separator: "\n").utf8)),
            FuzzSeed("ping", session([#"{"jsonrpc":"2.0","id":"p","method":"ping"}"#])),
            FuzzSeed("vm-list", session([call(2, "vm_list", "{}")])),
            FuzzSeed(
                "vm-create",
                session([
                    call(
                        2, "vm_create",
                        ##"{"name":"dev","image":"https://mirror.example/os.qcow2","checksum":"sha256:\##(String(repeating: "0a", count: 32))","user_data":"#cloud-config\nhostname: dev\n","wait_seconds":0}"##
                    )
                ])),
            FuzzSeed("clipboard", session([call(2, "vm_write_clipboard", #"{"vm":"dev","image":"\#(png)"}"#)])),
            FuzzSeed("bad-json", session(["{\"jsonrpc\":\"2.0\",\"id\":", #"{"id":3,"method":"ping"}"#])),
            FuzzSeed(
                "batch",
                session([#"[{"jsonrpc":"2.0","id":2,"method":"ping"},{"jsonrpc":"2.0","id":3,"method":"ping"}]"#])),
            FuzzSeed(
                "duplicate-id",
                session([call(5, "vm_events", #"{"wait_seconds":30,"after":1000000}"#), call(5, "vm_list", "{}")])),
            FuzzSeed(
                "cancellation",
                session([
                    call(6, "vm_events", #"{"wait_seconds":30,"after":1000000}"#),
                    #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":6}}"#,
                ])),
            FuzzSeed(
                "resources",
                session([
                    #"{"jsonrpc":"2.0","id":2,"method":"resources/list"}"#,
                    #"{"jsonrpc":"2.0","id":3,"method":"resources/templates/list"}"#,
                    #"{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"osmates://dev/events"}}"#,
                ])),
            FuzzSeed(
                "skills",
                Array(
                    [
                        #"{"jsonrpc":"2.0","id":1,"method":"skills/list","params":{\#(meta)}}"#,
                        #"{"jsonrpc":"2.0","id":2,"method":"skills/get","params":{"uri":"skill://osmates/SKILL.md",\#(meta)}}"#,
                        #"{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"skill://osmates/SKILL.md",\#(meta)}}"#,
                    ].joined(separator: "\n").utf8)),
        ]
    }
}
