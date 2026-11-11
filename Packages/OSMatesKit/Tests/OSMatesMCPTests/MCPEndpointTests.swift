import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesMCP

// ADR-0150 points 4 to 9.
@Suite(.timeLimit(.minutes(1))) struct MCPEndpointTests {
    let clock = Locked(Date(timeIntervalSince1970: 2_000_000_000))
    let daemon: FakeRemoteSessionOpener

    init() {
        let clock = clock
        daemon = FakeRemoteSessionOpener(expiresAt: clock.value.addingTimeInterval(60), now: { clock.value })
    }

    func endpoint(
        limits: MCPEndpoint.Limits = MCPEndpoint.Limits(), activity: @escaping @Sendable () -> Void = {},
        slow: Slow? = nil, progress: Bool = false, changes: ResourceChanges? = nil
    ) -> MCPEndpoint {
        let clock = clock
        return MCPEndpoint(
            rules: .local, opener: daemon, limits: limits, activity: activity, now: { clock.value },
            makeServer: { link, send in
                let toolbox = VirtualMachineToolbox(
                    service: link.service, jobs: link.jobs, access: link.access, recognizer: FakeTextRecognizer(),
                    profile: link.session.profile, openFile: { _ in throw ServiceError.invalidInput("no files") },
                    openSource: { _ in throw ServiceError.invalidInput("no files") })
                return MCPServer(
                    toolbox: ScriptedToolbox(base: toolbox, slow: slow, progress: progress, changes: changes),
                    name: "osmates", version: "1.0", instructions: VirtualMachineToolbox.instructions, routing: send)
            })
    }

    static func message(_ id: Int?, _ method: String, _ params: [String: JSONValue] = [:]) -> JSONValue {
        var message: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method), "params": .object(params)]
        if let id {
            message["id"] = .number(Double(id))
        }
        return .object(message)
    }

    static func modern(_ id: Int?, _ method: String, _ params: [String: JSONValue] = [:]) -> JSONValue {
        var params = params
        var meta: [String: JSONValue] = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [:],
        ]
        if case .object(let given)? = params["_meta"] {
            meta.merge(given) { $1 }
        }
        params["_meta"] = .object(meta)
        return message(id, method, params)
    }

    static let initialize = message(
        1, "initialize",
        ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "Old Client", "version": "1"]])
    static let legacyHeader = ["MCP-Protocol-Version": "2025-06-18"]
    static let challenge = HTTPField("WWW-Authenticate", #"Bearer realm="OSMates""#)

    func post(
        _ endpoint: MCPEndpoint, _ message: JSONValue, token: String? = nil, fields: [String: String] = [:]
    ) async throws -> HTTPReply {
        var all = [
            "Host": "127.0.0.1:7330", "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream", "Authorization": "Bearer \(token ?? daemon.secret.text)",
        ]
        if message["params"]?["_meta"]?["io.modelcontextprotocol/protocolVersion"] != nil {
            all["MCP-Protocol-Version"] = "2026-07-28"
            all["Mcp-Method"] = message["method"]?.stringValue
            let params = message["params"]
            if let name = (params?["name"] ?? params?["uri"] ?? params?["taskId"])?.stringValue {
                all["Mcp-Name"] = name
            }
        }
        all.merge(fields) { $1 }
        let head = HTTPHead(method: "POST", target: "/mcp", fields: all.map { HTTPField($0.key, $0.value) })
        return await endpoint.respond(to: head, body: try JSONEncoder().encode(message), peer: "127.0.0.1:50000")
    }

    func request(_ endpoint: MCPEndpoint, _ method: String, session: String? = nil, _ fields: [String: String] = [:])
        async -> HTTPReply
    {
        var all = [
            "Host": "127.0.0.1:7330", "Accept": "text/event-stream", "Authorization": "Bearer \(daemon.secret.text)",
        ]
        if let session {
            all["Mcp-Session-Id"] = session
        }
        all.merge(fields) { $1 }
        let head = HTTPHead(method: method, target: "/mcp", fields: all.map { HTTPField($0.key, $0.value) })
        return await endpoint.respond(to: head, body: Data(), peer: "127.0.0.1:50000")
    }

    func response(_ reply: HTTPReply) async throws -> (JSONValue, [HTTPField]) {
        try await ReplyReading.response(reply)
    }

    func answer(_ reply: HTTPReply) -> HTTPAnswer? {
        ReplyReading.answer(reply)
    }

    // An older client's session, with its Mcp-Session-Id.
    func legacySession(_ endpoint: MCPEndpoint) async throws -> [String: String] {
        let (_, fields) = try await response(try await post(endpoint, Self.initialize))
        let id = try #require(fields.first { $0.name == "Mcp-Session-Id" }?.value)
        return Self.legacyHeader.merging(["Mcp-Session-Id": id]) { $1 }
    }

    // What clients send once their sessions are gone: a 2026-07-28 POST, and an older client's POST, GET and DELETE.
    func everyEra(_ endpoint: MCPEndpoint, legacy fields: [String: String]) async throws -> [HTTPReply] {
        try await [
            post(endpoint, Self.modern(2, "tools/list")), post(endpoint, Self.message(3, "tools/list"), fields: fields),
            request(endpoint, "GET", fields), request(endpoint, "DELETE", fields),
        ]
    }

    // An older client's session the previous helper drained, which `next` keeps for its token.
    func keptSession() async throws -> (next: MCPEndpoint, fields: [String: String], kept: RemoteDetachedSession) {
        let before = endpoint()
        let fields = try await legacySession(before)
        _ = try await post(before, Self.message(nil, "notifications/initialized"), fields: fields)
        let handed = await before.drain()
        let kept = try #require(handed.first)
        let next = endpoint()
        await next.keep(open: [kept.id], detached: handed, sequence: 2)
        return (next, fields, kept)
    }

    func until(_ condition: @escaping @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw EndpointFailure(description: "timed out") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func expectRefused(_ replies: [HTTPReply], _ comment: Comment) {
        for reply in replies {
            #expect(answer(reply)?.status == 401, comment)
            #expect(answer(reply)?.fields.contains(Self.challenge) == true, comment)
        }
    }

    @Test func everyRequestNeedsATokenThePersonMade() async throws {
        let endpoint = endpoint()
        let unknown = try await post(endpoint, Self.modern(1, "tools/list"), token: RemoteTokenSecret.make().text)
        #expect(answer(unknown)?.status == 401)
        #expect(answer(unknown)?.fields.contains(HTTPField("WWW-Authenticate", #"Bearer realm="OSMates""#)) == true)
        let none = try await post(endpoint, Self.modern(2, "tools/list"), fields: ["Authorization": ""])
        #expect(answer(none)?.status == 401)
        let notification = try await post(
            endpoint, Self.modern(nil, "notifications/cancelled"), token: RemoteTokenSecret.make().text)
        #expect(answer(notification)?.status == 401)
        let rebound = try await post(endpoint, Self.modern(3, "tools/list"), fields: ["Host": "evil.example:7330"])
        #expect(answer(rebound)?.status == 421)
        let page = try await post(endpoint, Self.modern(4, "tools/list"), fields: ["Origin": "https://evil.example"])
        #expect(answer(page)?.status == 403)
        #expect(daemon.opened.isEmpty)
    }

    // What the listener checks before it reads a body: the screen and a bearer token of a token's form.
    @Test func theScreenNeedsNoBody() {
        let endpoint = endpoint()
        let fields = [HTTPField("Host", "127.0.0.1:7330"), HTTPField("Authorization", "Bearer \(daemon.secret.text)")]
        #expect(endpoint.screen(HTTPHead(method: "POST", target: "/mcp", fields: fields)) == nil)
        #expect(endpoint.screen(HTTPHead(method: "POST", target: "/mcp", fields: [fields[0]]))?.status == 401)
        let malformed = [fields[0], HTTPField("Authorization", "Bearer osm_short")]
        #expect(endpoint.screen(HTTPHead(method: "POST", target: "/mcp", fields: malformed))?.status == 401)
        #expect(endpoint.screen(HTTPHead(method: "POST", target: "/other", fields: fields))?.status == 404)
        #expect(daemon.opened.isEmpty)
    }

    @Test func modernRequestsOfATokenShareOneSession() async throws {
        let endpoint = endpoint()
        let (listed, _) = try await response(try await post(endpoint, Self.modern(1, "tools/list")))
        let (again, _) = try await response(try await post(endpoint, Self.modern(1, "tools/list")))
        #expect(listed["result"]?["tools"]?.arrayValue?.isEmpty == false && again == listed, "ids are the client's")
        #expect(daemon.opened.count == 1 && daemon.opened.first?.hello.era == .modern)
        #expect(daemon.opened.first?.hello.address == "127.0.0.1:50000")
        #expect(await endpoint.sessionCount == 1)
    }

    // Two requests in flight with the same id each get their own progress and response, under the client's id.
    @Test func concurrentRequestsKeepTheirOwnIDsAndProgress() async throws {
        try await daemon.machine()
        let endpoint = endpoint(progress: true)
        func call(_ token: String) -> JSONValue {
            Self.modern(
                1, "tools/call",
                ["name": "vm_list", "arguments": ["include_stopped": true], "_meta": ["progressToken": .string(token)]])
        }
        async let first = post(endpoint, call("one"))
        async let second = post(endpoint, call("two"))
        for (reply, token) in [(try await first, "one"), (try await second, "two")] {
            let parts = try #require(await ReplyReading.ended(try ReplyReading.stream(reply)))
            let messages = parts.flatMap(ReplyReading.messages)
            let progress = messages.filter { $0["method"] == "notifications/progress" }
            #expect(progress.count == 2, "\(token)")
            #expect(progress.allSatisfy { $0["params"]?["progressToken"] == .string(token) }, "\(token)")
            #expect(messages.last?["id"] == 1 && messages.last?["result"] != nil, "\(token)")
        }
        #expect(daemon.opened.count == 1)
    }

    // The tasks extension over Streamable HTTP: each poll, update and cancel names its task in Mcp-Name.
    @Test func aTaskIsFollowedWithItsIDAsMcpName() async throws {
        try await daemon.machine()
        let endpoint = endpoint()
        let tasks: JSONValue = [
            "io.modelcontextprotocol/clientCapabilities": ["extensions": ["io.modelcontextprotocol/tasks": [:]]]
        ]
        let (created, _) = try await response(
            try await post(
                endpoint,
                Self.modern(1, "tools/call", ["name": "vm_start", "arguments": ["name": "dev"], "_meta": tasks])))
        let id = try #require(created["result"]?["taskId"]?.stringValue, "\(created)")
        let task: [String: JSONValue] = ["taskId": .string(id), "_meta": tasks]

        let (working, _) = try await response(try await post(endpoint, Self.modern(2, "tasks/get", task)))
        #expect(working["result"]?["status"] == "working", "\(working)")
        let update = task.merging(["inputResponses": ["approval": ["action": "accept"]]]) { $1 }
        let (updated, _) = try await response(try await post(endpoint, Self.modern(3, "tasks/update", update)))
        #expect(updated["result"]?["resultType"] == "complete" && updated["error"] == nil, "\(updated)")
        for method in ["tasks/get", "tasks/update", "tasks/cancel"] {
            let other = try await post(
                endpoint, Self.modern(4, method, update), fields: ["Mcp-Name": "job-000000000000"])
            let refused = try #require(answer(other), "\(method)")
            let code = (try? JSONDecoder().decode(JSONValue.self, from: refused.body))?["error"]?["code"]
            #expect(refused.status == 400 && code == -32020, "\(method)")
        }
        let (cancelled, _) = try await response(try await post(endpoint, Self.modern(5, "tasks/cancel", task)))
        #expect(cancelled["result"]?["resultType"] == "complete" && cancelled["error"] == nil, "\(cancelled)")
    }

    @Test func the2025_11_25TaskListIsNotFoundIn2026_07_28() async throws {
        let endpoint = endpoint()
        let tasks: JSONValue = [
            "io.modelcontextprotocol/clientCapabilities": ["extensions": ["io.modelcontextprotocol/tasks": [:]]]
        ]
        for (index, meta) in [tasks, [:]].enumerated() {
            let listing = try await post(endpoint, Self.modern(index + 1, "tasks/list", ["_meta": meta]))
            var answered: HTTPAnswer?
            for await part in try ReplyReading.stream(listing).parts {
                if case .answer(let answer) = part { answered = answer }
                break
            }
            let code = answered.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0.body) }?["error"]?["code"]
            #expect(answered?.status == 404 && code == -32601, "\(meta)")
        }
    }

    // A token's profile picks its tools and its grants what it reads, so only OSMates' own text is shared.
    @Test func whatATokensSessionSeesIsCachedForThatTokenAlone() async throws {
        try await daemon.machine()
        let endpoint = endpoint()
        let scopes: [(String, [String: JSONValue], JSONValue)] = [
            ("server/discover", [:], "public"), ("resources/templates/list", [:], "public"),
            ("resources/read", ["uri": "osmates://guide"], "public"), ("tools/list", [:], "private"),
            ("resources/list", [:], "private"), ("resources/read", ["uri": "osmates://dev/info"], "private"),
        ]
        for (index, (method, params, scope)) in scopes.enumerated() {
            let (answered, _) = try await response(try await post(endpoint, Self.modern(index + 1, method, params)))
            #expect(answered["result"]?["cacheScope"] == scope, "\(method) \(params): \(answered)")
        }
    }

    @Test func eachLegacySessionHasItsOwnServerAndAgentSession() async throws {
        let endpoint = endpoint()
        let (first, firstFields) = try await response(try await post(endpoint, Self.initialize))
        let (_, secondFields) = try await response(try await post(endpoint, Self.initialize))
        #expect(first["result"]?["protocolVersion"] == "2025-06-18")
        let one = try #require(firstFields.first { $0.name == "Mcp-Session-Id" }?.value)
        let two = try #require(secondFields.first { $0.name == "Mcp-Session-Id" }?.value)
        #expect(one != two && daemon.opened.count == 2)
        #expect(daemon.opened.allSatisfy { $0.hello.era == .legacy && $0.hello.reportedName == "Old Client" })

        let header = Self.legacyHeader
        let (listed, _) = try await response(
            try await post(
                endpoint, Self.message(2, "tools/list"), fields: header.merging(["Mcp-Session-Id": one]) { $1 }))
        #expect(listed["result"]?["tools"] != nil)
        let unknown = try await post(
            endpoint, Self.message(3, "tools/list"),
            fields: header.merging(["Mcp-Session-Id": RemoteSessionID().rawValue]) { $1 })
        #expect(answer(unknown)?.status == 404)
        let missing = try await post(endpoint, Self.message(4, "tools/list"), fields: header)
        #expect(answer(missing)?.status == 400)

        #expect(answer(await request(endpoint, "DELETE", session: one))?.status == 200)
        #expect(daemon.ended == [daemon.opened[0].session.id])
        let gone = try await post(
            endpoint, Self.message(5, "tools/list"), fields: header.merging(["Mcp-Session-Id": one]) { $1 })
        #expect(answer(gone)?.status == 404)
        #expect(answer(await request(endpoint, "GET"))?.status == 405, "GET without a session is 405")
        #expect(await endpoint.sessionCount == 1)
    }

    // Another token of the person's, which osmatesd takes, finds no session of the first.
    @Test func aLegacySessionIdIsItsTokensAlone() async throws {
        let endpoint = endpoint()
        let fields = try await legacySession(endpoint)
        let stranger = try await post(
            endpoint, Self.message(2, "tools/list"), token: daemon.otherSecret.text, fields: fields)
        #expect(answer(stranger)?.status == 404)
        #expect(daemon.opened.count == 1)
    }

    // A DELETE or GET of a version this endpoint does not serve is 400, and the session goes on.
    @Test func aDeleteOfAnUnservedVersionEndsNothing() async throws {
        let endpoint = endpoint()
        let fields = try await legacySession(endpoint)
        let session = try #require(fields["Mcp-Session-Id"])
        let refused = await request(endpoint, "DELETE", session: session, ["MCP-Protocol-Version": "2099-01-01"])
        #expect(answer(refused)?.status == 400)
        let stream = await request(endpoint, "GET", session: session, ["MCP-Protocol-Version": "2099-01-01"])
        #expect(answer(stream)?.status == 400)
        #expect(daemon.ended.isEmpty && daemon.closed.isEmpty)
        #expect(await endpoint.sessionCount == 1)
    }

    @Test func closingTheStreamCancelsAModernCall() async throws {
        let slow = Slow()
        let endpoint = endpoint(slow: slow)
        let reply = try ReplyReading.stream(
            try await post(endpoint, Self.modern(7, "tools/call", ["name": "vm_list", "arguments": [:]])))
        try await slow.started()
        reply.clientClosed()
        try await slow.cancelled()
        let parts = try #require(await ReplyReading.ended(reply))
        #expect(parts.isEmpty, "a cancelled request gets no response")
    }

    // MCP 2025-11-25: a disconnection is no cancel.
    @Test func anOlderClientsDisconnectionLeavesItsCallRunning() async throws {
        let slow = Slow()
        let endpoint = endpoint(slow: slow)
        let fields = try await legacySession(endpoint)
        let reply = try ReplyReading.stream(
            try await post(
                endpoint, Self.message(7, "tools/call", ["name": "vm_list", "arguments": [:]]), fields: fields))
        try await slow.started()
        reply.clientClosed()
        try await Task.sleep(for: .milliseconds(200))
        #expect(slow.cancelledCalls == 0)

        let cancel = Self.message(nil, "notifications/cancelled", ["requestId": 7])
        #expect(answer(try await post(endpoint, cancel, fields: fields))?.status == 202)
        try await slow.cancelled()
    }

    @Test func idleSessionsEndAndOsmatesdIsTold() async throws {
        let endpoint = endpoint(limits: MCPEndpoint.Limits(idle: .zero))
        _ = try await response(try await post(endpoint, Self.modern(1, "tools/list")))
        await endpoint.sweep()
        #expect(await endpoint.sessionCount == 0)
        #expect(daemon.ended == daemon.opened.map(\.session.id))
    }

    // ADR-0150 point 7.
    @Test func anExpiredTokenEndsItsSessionsInBothEras() async throws {
        let endpoint = endpoint()
        _ = try await response(try await post(endpoint, Self.modern(1, "tools/list")))
        let fields = try await legacySession(endpoint)
        #expect(await endpoint.sessionCount == 2)

        clock.withLock { $0 = $0.addingTimeInterval(60) }
        #expect(answer(try await post(endpoint, Self.modern(2, "tools/list")))?.status == 401)
        #expect(answer(try await post(endpoint, Self.message(3, "tools/list"), fields: fields))?.status == 401)
        #expect(Set(daemon.ended) == Set(daemon.opened.map(\.session.id)))
        #expect(await endpoint.sessionCount == 0)
        #expect(answer(try await post(endpoint, Self.modern(4, "tools/list")))?.status == 401, "osmatesd refuses it")
        #expect(daemon.opened.count == 2)
    }

    // ADR-0150 point 7: a token whose sessions are gone from the helper gets 401 still, never 404.
    @Test func aRevokedTokenGets401InBothErasOnceItsSessionsAreGone() async throws {
        let endpoint = endpoint()
        _ = try await response(try await post(endpoint, Self.modern(1, "tools/list")))
        let fields = try await legacySession(endpoint)
        daemon.revoke(daemon.secret)
        await endpoint.keep(open: [], detached: [], sequence: .max)
        #expect(await endpoint.sessionCount == 0)

        expectRefused(try await everyEra(endpoint, legacy: fields), "revoked")
        #expect(daemon.opened.count == 2)
    }

    @Test func anExpiredTokenGets401InBothErasAfterTheSweep() async throws {
        let endpoint = endpoint()
        _ = try await response(try await post(endpoint, Self.modern(1, "tools/list")))
        let fields = try await legacySession(endpoint)
        clock.withLock { $0 = $0.addingTimeInterval(60) }
        await endpoint.sweep()
        #expect(await endpoint.sessionCount == 0)

        expectRefused(try await everyEra(endpoint, legacy: fields), "expired")
        #expect(daemon.opened.count == 2)
    }

    // An Mcp-Session-Id the endpoint doesn't have is 404 for a token osmatesd takes, and the client starts over.
    @Test func aSessionThatIsGoneIs404OnlyForATokenOsmatesdTakes() async throws {
        let endpoint = endpoint()
        let live = try await legacySession(endpoint)
        let gone = Self.legacyHeader.merging(["Mcp-Session-Id": RemoteSessionID().rawValue]) { $1 }
        let stranger = ["Authorization": "Bearer \(RemoteTokenSecret.make().text)"]

        let taken = try await [
            post(endpoint, Self.message(2, "tools/list"), fields: gone), request(endpoint, "GET", gone),
            request(endpoint, "DELETE", gone),
            post(endpoint, Self.message(3, "tools/list"), token: daemon.otherSecret.text, fields: live),
        ]
        #expect(taken.map { answer($0)?.status } == [404, 404, 404, 404])
        let refused = try await [
            post(endpoint, Self.message(4, "tools/list"), fields: gone.merging(stranger) { $1 }),
            request(endpoint, "GET", gone.merging(stranger) { $1 }),
            request(endpoint, "DELETE", gone.merging(stranger) { $1 }),
            post(endpoint, Self.message(5, "tools/list"), fields: live.merging(stranger) { $1 }),
        ]
        expectRefused(refused, "a token osmatesd doesn't know")
        #expect(await endpoint.sessionCount == 1 && daemon.ended.isEmpty && daemon.opened.count == 1)
    }

    @Test func theSweepEndsSessionsWhoseTokenExpired() async throws {
        let endpoint = endpoint()
        _ = try await response(try await post(endpoint, Self.modern(1, "tools/list")))
        _ = try await legacySession(endpoint)
        await endpoint.sweep()
        #expect(await endpoint.sessionCount == 2)
        clock.withLock { $0 = $0.addingTimeInterval(60) }
        await endpoint.sweep()
        #expect(await endpoint.sessionCount == 0 && daemon.ended.count == 2)
    }

    @Test func sessionsOsmatesdNoLongerHasEnd() async throws {
        let endpoint = endpoint()
        _ = try await response(try await post(endpoint, Self.modern(1, "tools/list")))
        await endpoint.keep(open: [], detached: [], sequence: 1)
        #expect(await endpoint.sessionCount == 1, "a state from before it says nothing of it")
        await endpoint.keep(open: [], detached: [], sequence: .max)
        #expect(await endpoint.sessionCount == 0)
        #expect(daemon.ended.isEmpty && daemon.closed == daemon.opened.map(\.session.id))
    }

    @Test func anEndedSessionEndsItsOpenAnswers() async throws {
        let slow = Slow()
        let changes = ResourceChanges()
        let endpoint = endpoint(slow: slow, changes: changes)
        let listen = Self.modern(
            9, "subscriptions/listen", ["notifications": ["resourceSubscriptions": ["osmates://machines"]]])
        let listening = try ReplyReading.stream(try await post(endpoint, listen))
        let calling = try ReplyReading.stream(
            try await post(endpoint, Self.modern(7, "tools/call", ["name": "vm_list", "arguments": [:]])))
        try await slow.started()
        await endpoint.keep(open: [], detached: [], sequence: .max)
        let listened = try #require(await ReplyReading.ended(listening), "the listen ends")
        #expect(
            listened.flatMap(ReplyReading.messages).first?["method"] == "notifications/subscriptions/acknowledged")
        #expect(await ReplyReading.ended(calling) != nil, "the call's answer ends")

        let fields = try await legacySession(endpoint)
        let legacyCall = try ReplyReading.stream(
            try await post(
                endpoint, Self.message(8, "tools/call", ["name": "vm_list", "arguments": [:]]), fields: fields))
        try await slow.started(2)
        #expect(answer(await request(endpoint, "DELETE", session: fields["Mcp-Session-Id"]))?.status == 200)
        #expect(await ReplyReading.ended(legacyCall) != nil, "a DELETE ends the call's answer")

        let draining = try ReplyReading.stream(
            try await post(endpoint, Self.modern(10, "tools/call", ["name": "vm_list", "arguments": [:]])))
        try await slow.started(3)
        _ = await endpoint.drain()
        #expect(await ReplyReading.ended(draining) != nil, "a drain ends the call's answer")
    }

    // ADR-0150 point 9.
    @Test func drainHandsSessionsOverAndTheNextHelperTakesAnOlderClientsBack() async throws {
        let endpoint = endpoint()
        _ = try await response(try await post(endpoint, Self.modern(1, "tools/list")))
        let fields = try await legacySession(endpoint)
        _ = try await post(endpoint, Self.message(nil, "notifications/initialized"), fields: fields)

        let handed = await endpoint.drain()
        #expect(handed.count == 2 && Set(handed.map(\.id)) == Set(daemon.opened.map(\.session.id)))
        let older = try #require(handed.first { $0.era == .legacy })
        #expect(older.mcpSession == fields["Mcp-Session-Id"] && older.handoff != nil)
        #expect(older.address == "127.0.0.1:50000" && handed.first { $0.era == .modern }?.handoff == nil)
        #expect(answer(try await post(endpoint, Self.modern(3, "tools/list")))?.status == 503)

        let next = self.endpoint()
        await next.keep(open: Set(handed.map(\.id)), detached: handed.filter { $0.era == .legacy }, sequence: 2)
        let (listed, _) = try await response(try await post(next, Self.message(4, "tools/list"), fields: fields))
        #expect(listed["result"]?["tools"] != nil, "the replayed initialize agreed its version")
        #expect(daemon.opened.last?.hello.resuming == older.id)
    }

    @Test func concurrentRequestsTakeAKeptSessionBackOnce() async throws {
        let (next, fields, kept) = try await keptSession()
        daemon.hold()
        async let stream = request(next, "GET", session: fields["Mcp-Session-Id"], Self.legacyHeader)
        async let listing = post(next, Self.message(2, "tools/list"), fields: fields)
        async let stranger = post(
            next, Self.message(3, "tools/list"), token: RemoteTokenSecret.make().text, fields: fields)
        let daemon = daemon
        try await until { daemon.waiting == 1 }
        try await until { await next.restorationWaiters == 2 }
        #expect(daemon.waiting == 1, "one request asks osmatesd for it")
        daemon.release()

        let (listed, _) = try await response(try await listing)
        #expect(listed["result"]?["tools"] != nil)
        _ = try ReplyReading.stream(await stream)
        let refused = try await stranger
        #expect(answer(refused)?.status == 401)
        #expect(daemon.opened.filter { $0.hello.resuming == kept.id }.count == 1)
        #expect(await next.sessionCount == 1)
    }

    // Another token of the person's gets 404 and leaves the session to its own, before osmatesd's next state.
    @Test func anotherTokenLeavesAKeptSessionToItsOwnToken() async throws {
        let (next, fields, kept) = try await keptSession()
        let other = fields.merging(["Authorization": "Bearer \(daemon.otherSecret.text)"]) { $1 }
        let stranger = try await [
            post(next, Self.message(2, "tools/list"), token: daemon.otherSecret.text, fields: fields),
            request(next, "GET", other),
        ]
        #expect(stranger.map { answer($0)?.status } == [404, 404])

        let (listed, _) = try await response(try await post(next, Self.message(3, "tools/list"), fields: fields))
        #expect(listed["result"]?["tools"] != nil)
        #expect(
            daemon.opened.filter { $0.hello.resuming == kept.id }.map(\.hello.credential) == [
                .token(daemon.secret.digest)
            ])
    }

    // ADR-0150 point 7: a request that waited for another's failed restoration has its own token checked.
    @Test func aRefusedTokenThatWaitedForAFailedRestorationGets401() async throws {
        let (next, fields, _) = try await keptSession()
        daemon.hold()
        async let stranger = post(
            next, Self.message(2, "tools/list"), token: daemon.otherSecret.text, fields: fields)
        let daemon = daemon
        try await until { daemon.waiting == 1 }
        async let refused = post(
            next, Self.message(3, "tools/list"), token: RemoteTokenSecret.make().text, fields: fields)
        try await until { await next.restorationWaiters == 1 }
        daemon.release()

        #expect(answer(try await stranger)?.status == 404)
        expectRefused([try await refused], "a waiter's token osmatesd doesn't know")
        let (listed, _) = try await response(try await post(next, Self.message(4, "tools/list"), fields: fields))
        #expect(listed["result"]?["tools"] != nil, "the session is still its token's")
    }

    @Test func aTokenThatWaitedForAnotherTokensAttemptTakesItsSessionBack() async throws {
        let (next, fields, kept) = try await keptSession()
        daemon.hold()
        async let stranger = post(
            next, Self.message(2, "tools/list"), token: daemon.otherSecret.text, fields: fields)
        let daemon = daemon
        try await until { daemon.waiting == 1 }
        async let owner = post(next, Self.message(3, "tools/list"), fields: fields)
        try await until { await next.restorationWaiters == 1 }
        daemon.release()

        #expect(answer(try await stranger)?.status == 404)
        let (listed, _) = try await response(try await owner)
        #expect(listed["result"]?["tools"] != nil)
        #expect(daemon.opened.filter { $0.hello.resuming == kept.id }.count == 1)
    }

    @Test func onlyARequestThatReachedItsSessionCounts() async throws {
        let count = Locked(0)
        let endpoint = endpoint(activity: { count.withLock { $0 += 1 } })
        _ = try await post(endpoint, Self.modern(1, "tools/list"), token: RemoteTokenSecret.make().text)
        _ = try await post(endpoint, Self.modern(2, "tools/list"), fields: ["Host": "evil.example:7330"])
        #expect(count.value == 0)
        _ = try await post(endpoint, Self.modern(3, "tools/list"))
        #expect(count.value == 1)
    }
}
