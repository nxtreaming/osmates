import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// One HTTP exchange's messages: a JSON answer or an SSE stream (ADR-0150 point 5).
final class MCPExchange: Sendable {
    enum Kind: Hashable, Sendable {
        case request(id: JSONValue, era: RemoteEra, acceptsJSON: Bool, acceptsStream: Bool)
        case session
    }

    let kind: Kind
    let reply: HTTPReplyStream
    // Sent with the answer, such as an initialize's Mcp-Session-Id.
    private let fields: [HTTPField]
    private let begun = Mutex(false)

    init(kind: Kind, fields: [HTTPField] = [], whenClientCloses: @escaping @Sendable () -> Void = {}) {
        self.kind = kind
        self.fields = fields
        reply = HTTPReplyStream(heartbeat: StreamableHTTPExchange.keepAlive, whenClientCloses: whenClientCloses)
        if case .session = kind {
            begun.withLock { begun in
                begun = true
                reply.yield(.begin(StreamableHTTPExchange.streamFields + fields))
            }
        }
    }

    func yield(_ message: JSONValue) {
        begun.withLock { begun in
            if !begun, case .request(let id, let era, let acceptsJSON, let acceptsStream) = kind {
                if acceptsJSON, StreamableHTTPExchange.isFinal(message, of: id) {
                    begun = true
                    reply.yield(
                        .answer(.json(StreamableHTTPExchange.status(of: message, era: era), message, fields: fields)))
                    return
                }
                guard acceptsStream else { return }
                begun = true
                reply.yield(.begin(StreamableHTTPExchange.streamFields + fields))
            }
            reply.yield(.body(StreamableHTTPExchange.event(message)))
        }
    }

    func finish() {
        reply.finish()
    }
}

// Requests reach the server under the helper's own ids, so two exchanges never share one.
final class MCPRouteTable: Sendable {
    private struct Entry {
        let original: JSONValue
        let exchange: MCPExchange
    }

    private struct State {
        var requests: [JSONValue: Entry] = [:]
        var stream: MCPExchange?
    }

    private let state = Mutex(State())

    func register(_ id: JSONValue, original: JSONValue, exchange: MCPExchange) {
        state.withLock { $0.requests[id] = Entry(original: original, exchange: exchange) }
    }

    // Nil once the exchange ended.
    @discardableResult
    func remove(_ id: JSONValue) -> MCPExchange? {
        state.withLock { $0.requests.removeValue(forKey: id)?.exchange }
    }

    // An older client's notifications/cancelled names its own id, which only a running request still maps.
    func helperID(of original: JSONValue) -> JSONValue? {
        state.withLock { state in state.requests.first { $0.value.original == original }?.key }
    }

    var inFlight: Int { state.withLock { $0.requests.count } }

    var runningIDs: [JSONValue] { state.withLock { Array($0.requests.keys) } }

    // The previous stream, which its client gets no more of.
    func setStream(_ stream: MCPExchange?) -> MCPExchange? {
        state.withLock { state in
            defer { state.stream = stream }
            return state.stream
        }
    }

    func deliver(_ message: JSONValue, _ route: MCPRoute) {
        switch route {
        case .session:
            state.withLock { $0.stream }?.yield(message)
        case .request(let id):
            let (entry, isFinal) = state.withLock { state -> (Entry?, Bool) in
                guard let entry = state.requests[id] else { return (nil, false) }
                let isFinal = StreamableHTTPExchange.isFinal(message, of: id)
                if isFinal {
                    state.requests[id] = nil
                }
                return (entry, isFinal)
            }
            guard let entry else { return }
            entry.exchange.yield(Self.restoring(entry.original, for: id, in: message))
            if isFinal {
                entry.exchange.finish()
            }
        }
    }

    func finishAll() {
        let exchanges = state.withLock { state in
            defer { state = State() }
            return state.requests.values.map(\.exchange) + [state.stream].compactMap { $0 }
        }
        for exchange in exchanges {
            exchange.finish()
        }
    }

    // The client's id where the server wrote the helper's: a response's id and a listen's subscription id.
    static func restoring(_ original: JSONValue, for id: JSONValue, in message: JSONValue) -> JSONValue {
        guard case .object(var members) = message else { return message }
        if members["id"] == id {
            members["id"] = original
        }
        if case .object(var params)? = members["params"], case .object(var meta)? = params["_meta"],
            meta[MCPServer.subscriptionKey] == id
        {
            meta[MCPServer.subscriptionKey] = original
            params["_meta"] = .object(meta)
            members["params"] = .object(params)
        }
        return .object(members)
    }
}

// One agent session in the helper: per token or cloud grant for 2026-07-28, per Mcp-Session-Id before (ADR-0150 point
// 8, ADR-0194).
actor RemoteMCPSession {
    let link: any RemoteSessionLink
    let era: RemoteEra
    // The caller's: its token's digest, or its grant, whose access tokens change as they are refreshed.
    let key: String
    // An older client's Mcp-Session-Id.
    let mcpSession: String?
    // Where its client connected from, which a drain hands over.
    let address: String
    private let table = MCPRouteTable()
    private let server: MCPServer
    private let prefix: String
    private var count: UInt64 = 0
    private var lastRequest: ContinuousClock.Instant
    private var ended = false

    init(
        link: any RemoteSessionLink, era: RemoteEra, key: String, mcpSession: String?, address: String,
        prefix: String, makeServer: MCPEndpoint.ServerMaker
    ) {
        self.link = link
        self.era = era
        self.key = key
        self.mcpSession = mcpSession
        self.address = address
        self.prefix = prefix
        let table = table
        server = makeServer(link) { message, route in table.deliver(message, route) }
        lastRequest = .now
    }

    var id: RemoteSessionID { link.session.id }

    nonisolated func hasExpired(at now: Date) -> Bool {
        link.session.expiresAt.map { now >= $0 } ?? false
    }

    // osmatesd's state of `sequence` lists the sessions it has, those it opened since aside.
    func ended(given open: Set<RemoteSessionID>, at sequence: UInt64) -> Bool {
        link.session.opened <= sequence && !open.contains(link.session.id)
    }

    // Replays what an older client's session was in the helper before (ADR-0093 point 15).
    func resume(_ handoff: MCPHandoff) async {
        await server.resume(handoff)
    }

    // A 2026-07-28 client that closes the stream cancels the request; an older client's disconnection does not.
    func request(_ post: StreamableHTTPExchange.Post, id original: JSONValue, fields: [HTTPField] = []) async
        -> MCPExchange
    {
        lastRequest = .now
        count += 1
        let id = JSONValue.string("\(prefix)-\(count)")
        let kind = MCPExchange.Kind.request(
            id: original, era: era, acceptsJSON: post.acceptsJSON, acceptsStream: post.acceptsStream)
        let exchange: MCPExchange
        if era == .modern {
            exchange = MCPExchange(kind: kind, fields: fields) { [weak self] in
                Task { await self?.cancel(id) }
            }
        } else {
            exchange = MCPExchange(kind: kind, fields: fields)
        }
        table.register(id, original: original, exchange: exchange)
        var message = post.message.replacing("id", with: id)
        // 2024-11-05's HTTP transport was HTTP+SSE: an initialize asking for it is offered the first Streamable one.
        if message["method"] == "initialize", message["params"]?["protocolVersion"] == "2024-11-05" {
            message = message.replacing(
                "params",
                with: (message["params"] ?? [:]).replacing(
                    "protocolVersion", with: .string(StreamableHTTPExchange.assumedLegacyVersion)))
        }
        await server.receive(Self.encoded(message))
        return exchange
    }

    // An older client's notification, such as notifications/initialized or a cancel of one of its requests.
    func notify(_ post: StreamableHTTPExchange.Post) async {
        lastRequest = .now
        var message = post.message
        if message["method"] == "notifications/cancelled" {
            guard let original = message["params"]?["requestId"], let id = table.helperID(of: original) else { return }
            table.remove(id)?.finish()
            message = message.replacing("params", with: (message["params"] ?? [:]).replacing("requestId", with: id))
        }
        await server.receive(Self.encoded(message))
    }

    // An older client's GET: the session's notifications from now on, on this stream alone.
    func openStream() -> MCPExchange {
        let exchange = MCPExchange(kind: .session)
        table.setStream(exchange)?.finish()
        return exchange
    }

    // The request's answer ends before the server hears of the cancel, which suppresses its response.
    private func cancel(_ id: JSONValue) async {
        guard let exchange = table.remove(id) else { return }
        exchange.finish()
        lastRequest = .now
        let cancelled: JSONValue = [
            "jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": id],
        ]
        await server.receive(Self.encoded(cancelled))
    }

    // No request for `limit`, and none running: a listen keeps a 2026-07-28 session.
    func isIdle(for limit: Duration, at now: ContinuousClock.Instant) -> Bool {
        table.inFlight == 0 && now - lastRequest >= limit
    }

    // The session ends: its exchanges close, its calls are cancelled, and osmatesd is told when `tell` asks.
    func end(telling: Bool) async {
        guard !ended else { return }
        ended = true
        for id in table.runningIDs {
            await cancel(id)
        }
        table.finishAll()
        await server.finish()
        if telling {
            await link.end()
        } else {
            await link.close()
        }
    }

    // Closing the exchanges cancels their calls; the session goes to osmatesd for the next helper.
    func drain() async -> RemoteDetachedSession? {
        guard !ended else { return nil }
        ended = true
        for id in table.runningIDs {
            await cancel(id)
        }
        table.finishAll()
        let handoff = era == .legacy ? try? await server.sessionHandoff().encoded() : nil
        await server.finish()
        await link.close()
        return RemoteDetachedSession(
            id: link.session.id, credential: link.session.credential, era: era, address: address,
            mcpSession: mcpSession, handoff: handoff, profile: link.session.profile)
    }

    static func encoded(_ message: JSONValue) -> Data {
        (try? JSONEncoder().encode(message)) ?? Data()
    }
}

extension JSONValue {
    func replacing(_ key: String, with value: JSONValue) -> JSONValue {
        guard case .object(var members) = self else { return self }
        members[key] = value
        return .object(members)
    }
}
