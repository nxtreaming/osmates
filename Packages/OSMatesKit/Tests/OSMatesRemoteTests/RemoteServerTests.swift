import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesRemote
import OSMatesTesting
import Synchronization
import Testing

// The end-to-end test: the helper's server on an ephemeral port with a fake osmatesd (ADR-0150 points 4, 5 and 8).
@Suite(.timeLimit(.minutes(1))) struct RemoteServerTests {
    let daemon = FakeRemoteSessionOpener()

    // The server binds a port of its own, which the endpoint's rules then name.
    func server(_ daemon: FakeRemoteSessionOpener? = nil) async throws -> (RemoteHTTPServer, URL, MCPEndpoint) {
        let late = LateEndpoint()
        let server = try await RemoteHTTPServer(host: "127.0.0.1", port: 0, endpoint: late)
        let address = "127.0.0.1:\(server.port)"
        let endpoint = MCPEndpoint(
            rules: MCPEndpointRules(path: "/mcp", hosts: [address], origins: ["http://\(address)"]),
            opener: daemon ?? self.daemon,
            makeServer: MCPEndpoint.sessionServer(version: "1.0", recognizer: FakeTextRecognizer()))
        late.answer(with: endpoint)
        return (server, try #require(URL(string: "http://\(address)/mcp")), endpoint)
    }

    // The response's bytes as the server wrote them: a JSON body, or the last event's data.
    func send(
        _ url: URL, _ message: JSONValue, token: String?, fields: [String: String] = [:]
    ) async throws -> (Data?, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(message)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        for (name, value) in fields {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        guard !data.isEmpty else { return (nil, http) }
        if http.value(forHTTPHeaderField: "Content-Type") == "text/event-stream" {
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("data: ") }
            return (Data(try #require(lines.last).dropFirst("data: ".count).utf8), http)
        }
        return (data, http)
    }

    func post(
        _ url: URL, _ message: JSONValue, token: String?, fields: [String: String] = [:]
    ) async throws -> (JSONValue?, HTTPURLResponse) {
        let (data, http) = try await send(url, message, token: token, fields: fields)
        return (try data.map { try JSONDecoder().decode(JSONValue.self, from: $0) }, http)
    }

    // Headers a 2026-07-28 request carries beside its body.
    static func modernFields(_ method: String, name: String? = nil) -> [String: String] {
        var fields = ["MCP-Protocol-Version": "2026-07-28", "Mcp-Method": method]
        fields["Mcp-Name"] = name
        return fields
    }

    static func modern(
        _ id: Int, _ method: String, _ params: [String: JSONValue] = [:], capabilities: JSONValue = [:]
    ) -> JSONValue {
        var params = params
        params["_meta"] = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": capabilities,
        ]
        return ["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": .object(params)]
    }

    // The tasks extension through the listener: each poll, update and cancel names its task in Mcp-Name.
    @Test func aClientFollowsATaskWithItsIDAsMcpName() async throws {
        try await daemon.machine()
        let (server, url, _) = try await server()
        defer { Task { await server.close() } }
        let tasks: JSONValue = ["extensions": ["io.modelcontextprotocol/tasks": [:]]]
        let (created, _) = try await post(
            url, Self.modern(1, "tools/call", ["name": "vm_start", "arguments": ["name": "dev"]], capabilities: tasks),
            token: daemon.secret.text, fields: Self.modernFields("tools/call", name: "vm_start"))
        let id = try #require(created?["result"]?["taskId"]?.stringValue, "\(String(describing: created))")
        let task: [String: JSONValue] = ["taskId": .string(id), "inputResponses": [:]]

        for (index, method) in ["tasks/get", "tasks/update", "tasks/cancel"].enumerated() {
            let (answered, response) = try await post(
                url, Self.modern(2 + index, method, task, capabilities: tasks), token: daemon.secret.text,
                fields: Self.modernFields(method, name: id))
            #expect(response.statusCode == 200, "\(method)")
            #expect(answered?["result"]?["resultType"] == "complete", "\(method): \(String(describing: answered))")
        }
        let (refused, response) = try await post(
            url, Self.modern(5, "tasks/get", task, capabilities: tasks), token: daemon.secret.text,
            fields: Self.modernFields("tasks/get", name: "job-000000000000"))
        #expect(response.statusCode == 400 && refused?["error"]?["code"] == -32020)
    }

    @Test func aClientListsTheToolsAndCallsOneIn2026_07_28() async throws {
        try await daemon.machine()
        let (server, url, _) = try await server()
        defer { Task { await server.close() } }
        let version = ["MCP-Protocol-Version": "2026-07-28"]

        let (listed, listing) = try await post(
            url, Self.modern(1, "tools/list"), token: daemon.secret.text,
            fields: version.merging(["Mcp-Method": "tools/list"]) { $1 })
        #expect(listing.statusCode == 200 && listing.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let tools = try #require(listed?["result"]?["tools"]?.arrayValue).compactMap { $0["name"]?.stringValue }
        #expect(tools.contains("vm_list") && tools.contains("screen_capture") && !tools.contains("vm_create"))

        let (called, calling) = try await post(
            url, Self.modern(2, "tools/call", ["name": "vm_list", "arguments": ["include_stopped": true]]),
            token: daemon.secret.text,
            fields: version.merging(["Mcp-Method": "tools/call", "Mcp-Name": "vm_list"]) { $1 })
        #expect(calling.statusCode == 200 && called?["id"] == 2)
        let text = called?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.contains("dev") && called?["result"]?["isError"] != true)
        #expect(daemon.opened.count == 1)

        let (_, refused) = try await post(
            url, Self.modern(3, "tools/list"), token: nil, fields: version.merging(["Mcp-Method": "tools/list"]) { $1 })
        #expect(refused.statusCode == 401 && refused.value(forHTTPHeaderField: "WWW-Authenticate") != nil)
        let (_, crossSite) = try await post(
            url, Self.modern(4, "tools/list"), token: daemon.secret.text,
            fields: version.merging(["Mcp-Method": "tools/list", "Origin": "https://evil.example"]) { $1 })
        #expect(crossSite.statusCode == 403)
    }

    @Test func anOlderClientInitializesAndGetsItsSession() async throws {
        try await daemon.machine()
        let (server, url, _) = try await server()
        defer { Task { await server.close() } }
        let initialize: JSONValue = [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": [
                "protocolVersion": "2025-03-26", "capabilities": [:], "clientInfo": ["name": "sdk", "version": "1"],
            ],
        ]
        let (initialized, response) = try await post(url, initialize, token: daemon.secret.text)
        #expect(initialized?["result"]?["protocolVersion"] == "2025-03-26")
        let session = try #require(response.value(forHTTPHeaderField: "Mcp-Session-Id"))

        let (accepted, _) = try await post(
            url, ["jsonrpc": "2.0", "method": "notifications/initialized"], token: daemon.secret.text,
            fields: ["Mcp-Session-Id": session])
        #expect(accepted == nil)
        let call: JSONValue = [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "vm_list", "arguments": ["include_stopped": true]],
        ]
        let (called, _) = try await post(url, call, token: daemon.secret.text, fields: ["Mcp-Session-Id": session])
        #expect(called?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("dev") == true)
        #expect(daemon.opened.map(\.hello.era) == [.legacy] && daemon.opened.first?.hello.reportedName == "sdk")
        #expect(daemon.opened.first?.hello.address.hasPrefix("127.0.0.1:") == true, "the trail's address")
    }

    // ADR-0150 point 5: the same bytes `osmates mcp` writes.
    @Test(arguments: AgentProfile.allCases)
    func whatAClientListsIsTheStdioServersByteForByte(_ profile: AgentProfile) async throws {
        let daemon = FakeRemoteSessionOpener(profile: profile)
        let (server, url, _) = try await server(daemon)
        defer { Task { await server.close() } }
        let lines = Locked<[Data]>([])
        let stdio = MCPServer(
            toolbox: VirtualMachineToolbox(
                service: daemon.supervisor, jobs: daemon.jobs, recognizer: FakeTextRecognizer(), profile: profile,
                openFile: { _ in throw ServiceError.invalidInput("no files") },
                openSource: { _ in throw ServiceError.invalidInput("no files") }),
            name: "osmates", version: "1.0", instructions: VirtualMachineToolbox.instructions,
            send: { message in lines.withLock { $0.append(StdioTransport.encoded(message) ?? Data()) } })
        func written(_ message: JSONValue) async throws -> Data {
            let before = lines.withLock { $0.count }
            await stdio.receive(try JSONEncoder().encode(message))
            let deadline = ContinuousClock.now + .seconds(10)
            while lines.withLock({ $0.count }) == before, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            return try #require(lines.withLock { $0.count > before ? $0[before] : nil })
        }

        for (id, method) in [(1, "tools/list"), (2, "server/discover"), (3, "resources/templates/list")] {
            let request = Self.modern(id, method)
            let (http, response) = try await send(
                url, request, token: daemon.secret.text, fields: Self.modernFields(method))
            #expect(response.statusCode == 200, "\(method)")
            #expect(http == (try await written(request)), "\(profile.rawValue) \(method) in 2026-07-28")
        }

        let initialize: JSONValue = [
            "jsonrpc": "2.0", "id": 4, "method": "initialize",
            "params": [
                "protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "sdk", "version": "1"],
            ],
        ]
        let (initialized, response) = try await send(url, initialize, token: daemon.secret.text)
        #expect(initialized == (try await written(initialize)), "\(profile.rawValue) initialize")
        let session = try #require(response.value(forHTTPHeaderField: "Mcp-Session-Id"))
        let legacy = ["Mcp-Session-Id": session, "MCP-Protocol-Version": "2025-06-18"]
        let note: JSONValue = ["jsonrpc": "2.0", "method": "notifications/initialized"]
        _ = try await send(url, note, token: daemon.secret.text, fields: legacy)
        await stdio.receive(try JSONEncoder().encode(note))
        let list: JSONValue = ["jsonrpc": "2.0", "id": 5, "method": "tools/list"]
        let (listed, _) = try await send(url, list, token: daemon.secret.text, fields: legacy)
        #expect(listed == (try await written(list)), "\(profile.rawValue) tools/list in 2025-06-18")
    }

    // ADR-0150 point 5: over HTTP the helper opens no file of this Mac for a client, whatever its profile allows.
    @Test func aClientOverHTTPGetsNoFileOfTheMac() async throws {
        let daemon = FakeRemoteSessionOpener(profile: .full)
        let (server, url, _) = try await server(daemon)
        defer { Task { await server.close() } }
        let (called, _) = try await post(
            url,
            Self.modern(1, "tools/call", ["name": "vm_import", "arguments": ["path": "/Users/Shared/dev"]]),
            token: daemon.secret.text, fields: Self.modernFields("tools/call", name: "vm_import"))
        #expect(called?["result"]?["isError"] == true)
        let text = called?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.contains("doesn't open this Mac's files"), "\(text)")
    }

    // ADR-0150 point 8: a token is the connection, so pooled TCP connections keep one lease.
    @Test func twoConnectionsOfOneTokenShareItsSessionAndAnotherTokenHasItsOwn() async throws {
        let (server, _, endpoint) = try await server()
        defer { Task { await server.close() } }
        func request(_ id: Int, _ secret: RemoteTokenSecret) throws -> String {
            let body = String(decoding: try JSONEncoder().encode(Self.modern(id, "tools/list")), as: UTF8.self)
            return "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nContent-Type: application/json\r\n"
                + "Accept: application/json, text/event-stream\r\nAuthorization: Bearer \(secret.text)\r\n"
                + "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/list\r\nConnection: close\r\n"
                + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
        }
        var connections: [LoopbackPeer] = []
        for _ in 0..<3 {
            connections.append(try await LoopbackPeer.connected(to: server.port))
        }
        for (index, (connection, secret)) in zip(connections, [daemon.secret, daemon.secret, daemon.otherSecret])
            .enumerated()
        {
            try await connection.send(try request(index + 1, secret))
            let (answer, closed) = await connection.readUntilClosed()
            #expect(answer.hasPrefix("HTTP/1.1 200") && answer.contains("\"tools\"") && closed, "\(index)")
        }

        let opened = daemon.opened
        #expect(opened.count == 2 && opened.allSatisfy { $0.hello.era == .modern })
        #expect(Set(opened.map(\.session.credential)).count == 2 && Set(opened.map(\.session.id)).count == 2)
        #expect(await endpoint.sessionCount == 2)
    }

    @Test func stalledRequestsHoldNoConnection() async throws {
        let endpoint = FakeRemoteEndpoint()
        let server = try await RemoteHTTPServer(
            host: "127.0.0.1", port: 0, endpoint: endpoint,
            limits: RemoteHTTPServer.Limits(connections: 3, idle: .milliseconds(400), request: .milliseconds(300)))
        defer { Task { await server.close() } }
        let port = server.port
        let head = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 1\r\n\r\n"
        var stalled: [LoopbackPeer] = []
        for _ in 0..<2 {
            stalled.append(try await LoopbackPeer.connected(to: port))
        }
        for connection in stalled {
            try await connection.send(head)
        }
        let partial = try await LoopbackPeer.connected(to: port)
        try await partial.send("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1")

        for connection in stalled {
            let (text, closed) = await connection.readUntilClosed()
            #expect(text.hasPrefix("HTTP/1.1 408") && closed)
        }
        let (nothing, gone) = await partial.readUntilClosed()
        #expect(nothing.isEmpty && gone)
        #expect(endpoint.requests == 0)

        let served = try await LoopbackPeer.connected(to: port)
        try await served.send(head + "x")
        let (answer, _) = await served.readUntilClosed()
        #expect(answer.hasPrefix("HTTP/1.1 200") && answer.hasSuffix("x"))
        #expect(endpoint.requests == 1)
    }

    // Two requests sent at once on one connection are each read and answered in turn.
    @Test func pipelinedRequestsAreAnsweredInTurn() async throws {
        let endpoint = FakeRemoteEndpoint()
        let server = try await RemoteHTTPServer(
            host: "127.0.0.1", port: 0, endpoint: endpoint, limits: RemoteHTTPServer.Limits(idle: .milliseconds(400)))
        defer { Task { await server.close() } }
        let port = server.port
        let connection = try await LoopbackPeer.connected(to: port)
        let request = { (body: String) in
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 1\r\n\r\n\(body)"
        }
        try await connection.send(request("a") + request("b"))
        let (text, closed) = await connection.readUntilClosed()
        #expect(text.components(separatedBy: "HTTP/1.1 200").count == 3 && text.hasSuffix("b") && closed)
        #expect(endpoint.requests == 2)
    }

    // ADR-0150 point 4: a client that resolves localhost to ::1 gets the same checks: Host `[::1]:7330`, then the token.
    @Test func aClientAtIPv6LoopbackNeedsAToken() async throws {
        let endpoint = MCPEndpoint(
            rules: .local, opener: daemon,
            makeServer: MCPEndpoint.sessionServer(version: "1.0", recognizer: FakeTextRecognizer()))
        let server = try await RemoteHTTPServer(host: LocalListener.ipv6Host, port: 0, endpoint: endpoint)
        defer { Task { await server.close() } }
        func exchange(_ token: RemoteTokenSecret?, host: String = "[::1]:7330") async throws -> String {
            let body = String(
                decoding: try JSONEncoder().encode(
                    [
                        "jsonrpc": "2.0", "id": 1, "method": "initialize",
                        "params": [
                            "protocolVersion": "2025-03-26", "capabilities": [:],
                            "clientInfo": ["name": "node", "version": "1"],
                        ],
                    ] as JSONValue), as: UTF8.self)
            let bearer = token.map { "Authorization: Bearer \($0.text)\r\n" } ?? ""
            let connection = try LoopbackPeer(.ipv6)
            try await connection.connect(UInt16(server.port))
            try await connection.send(
                "POST /mcp HTTP/1.1\r\nHost: \(host)\r\nContent-Type: application/json\r\n"
                    + "Accept: application/json, text/event-stream\r\n\(bearer)Connection: close\r\n"
                    + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)")
            return await connection.readUntilClosed().text
        }

        let refused = try await exchange(nil)
        #expect(refused.hasPrefix("HTTP/1.1 401") && refused.contains(#"WWW-Authenticate: Bearer realm="OSMates""#))
        #expect(try await exchange(daemon.secret, host: "evil.example:7330").hasPrefix("HTTP/1.1 421"))
        let initialized = try await exchange(daemon.secret)
        #expect(initialized.hasPrefix("HTTP/1.1 200") && initialized.contains("Mcp-Session-Id: "), "\(initialized)")
        #expect(initialized.contains(#""protocolVersion":"2025-03-26""#))
        let addresses = daemon.opened.map(\.hello.address)
        #expect(addresses.count == 1 && addresses.allSatisfy { $0.hasPrefix("[::1]:") }, "\(addresses)")
    }

    // A head the endpoint refuses is answered before its body, which is never read, and the connection closes.
    @Test func aRefusedHeadIsAnsweredBeforeItsBody() async throws {
        let endpoint = FakeRemoteEndpoint(refusing: true)
        let server = try await RemoteHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint)
        defer { Task { await server.close() } }
        let port = server.port
        let connection = try await LoopbackPeer.connected(to: port)
        try await connection.send("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 1000000\r\n\r\n")
        let (text, closed) = await connection.readUntilClosed()
        #expect(text.hasPrefix("HTTP/1.1 401") && closed)
        #expect(endpoint.requests == 0)
    }
}

// The endpoint made once the server listens, as its rules name the port the server bound; a request before then is
// refused as one without a token is.
final class LateEndpoint: RemoteEndpoint {
    private let endpoint = Mutex<(any RemoteEndpoint)?>(nil)

    func answer(with endpoint: any RemoteEndpoint) {
        self.endpoint.withLock { $0 = endpoint }
    }

    private var current: any RemoteEndpoint {
        endpoint.withLock { $0 } ?? FakeRemoteEndpoint(refusing: true)
    }

    func screen(_ head: HTTPHead) -> HTTPAnswer? {
        current.screen(head)
    }

    func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply {
        await current.respond(to: head, body: body, peer: peer)
    }

    func keep(open: Set<RemoteSessionID>, detached: [RemoteDetachedSession], sequence: UInt64) async {
        await current.keep(open: open, detached: detached, sequence: sequence)
    }

    func sweep() async {
        await current.sweep()
    }

    func drain() async -> [RemoteDetachedSession] {
        await current.drain()
    }

    func closeAll() async {
        await current.closeAll()
    }
}
