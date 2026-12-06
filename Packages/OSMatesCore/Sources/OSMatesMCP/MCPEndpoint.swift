import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// One listener's MCP endpoint, without sockets (ADR-0150 points 4 to 9).
public actor MCPEndpoint: CloudMCPEndpoint {
    public struct Limits: Sendable {
        // A session without a request for this long ends, as an agent's lease does by default (ADR-0077 point 9).
        public var idle: Duration
        // Tokens that open no session yet are checked with osmatesd at most this often a second.
        public var checksPerSecond: Int

        public init(idle: Duration = .seconds(30 * 60), checksPerSecond: Int = 20) {
            self.idle = idle
            self.checksPerSecond = checksPerSecond
        }
    }

    // The session's MCP server: the stdio server's name, version, instructions and tools, over the link's services.
    public typealias ServerMaker =
        @Sendable (any RemoteSessionLink, @escaping @Sendable (JSONValue, MCPRoute) async -> Void) -> MCPServer

    // No file of this Mac is opened for a client over HTTP (ADR-0150 point 5).
    public static func sessionServer(
        version: String, recognizer: any TextRecognizer, questionLinks: ApprovalLinkForm = .appScheme
    ) -> ServerMaker {
        { link, send in
            let toolbox = VirtualMachineToolbox(
                service: link.service, jobs: link.jobs, access: link.access, recognizer: recognizer,
                profile: link.session.profile, questionLinks: questionLinks, openFile: { _ in throw noMacFiles },
                openSource: { _ in throw noMacFiles })
            return MCPServer(
                toolbox: toolbox, name: "osmates", version: version, instructions: VirtualMachineToolbox.instructions,
                policy: link.policy, update: { try await link.service.status().update?.available }, routing: send)
        }
    }

    private static let noMacFiles = ServiceError.invalidInput(
        "Over HTTP, OSMates doesn't open this Mac's files for a client. Make the machine from installation media or "
            + "import it in OSMates or with `osmates mcp`.")

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    private let rules: MCPEndpointRules
    private let opener: any RemoteSessionOpener
    private let makeServer: ServerMaker
    private let limits: Limits
    // A request that reached its session, which keeps the Mac awake while clients are active (ADR-0150 point 10).
    private let activity: @Sendable () -> Void
    private let now: @Sendable () -> Date
    // The helper's ids for requests: unique in this process and the next, which may replay a session's lines.
    private let prefix = String(RemoteSessionID().rawValue.prefix(12))
    // A token's or a grant's 2026-07-28 requests share one session; an older client's are found by Mcp-Session-Id.
    private var modern: [String: RemoteMCPSession] = [:]
    private var legacy: [String: RemoteMCPSession] = [:]
    private var opening: [String: Task<RemoteMCPSession, any Error>] = [:]
    // Cloud clients' access tokens osmatesd took, with their grant, until they expire (ADR-0194).
    private var checked: [RemoteTokenDigest: CloudAccess] = [:]
    // Sessions osmatesd kept from the previous helper, until their client comes back.
    private var detached: [String: RemoteDetachedSession] = [:]
    private var restoring: [String: Task<Void, any Error>] = [:]
    // Requests waiting for another's restoration, which tests wait for.
    private(set) var restorationWaiters = 0
    private var checks: (second: Int64, count: Int) = (0, 0)
    private var draining = false

    public init(
        rules: MCPEndpointRules, opener: any RemoteSessionOpener, limits: Limits = Limits(),
        activity: @escaping @Sendable () -> Void = {}, now: @escaping @Sendable () -> Date = { .now },
        makeServer: @escaping ServerMaker
    ) {
        self.rules = rules
        self.opener = opener
        self.limits = limits
        self.activity = activity
        self.now = now
        self.makeServer = makeServer
    }

    // MARK: - Requests

    // Host, path, Origin, method and a bearer token of a token's form, which the listener checks before a body.
    public nonisolated func screen(_ head: HTTPHead) -> HTTPAnswer? {
        if let refusal = StreamableHTTPExchange.screen(head, rules: rules) {
            return refusal
        }
        return rules.bearer(head) == nil ? rules.unauthorized(refused: false) : nil
    }

    // Who sends a request: its session's key and the credential that opens one. A token is its own key; a cloud
    // client's access token stands for its grant, as osmatesd says once and then until it expires.
    struct Caller {
        let key: String
        let credential: RemoteCredential
        let token: RemoteTokenDigest
    }

    private func caller(of secret: RemoteTokenSecret) async throws -> Caller {
        let digest = secret.digest
        guard case .cloud = rules.credentials else {
            return Caller(key: "token:" + digest.hex, credential: .token(digest), token: digest)
        }
        let access: CloudAccess
        if let known = checked[digest] {
            guard known.expiresAt > now() else {
                checked[digest] = nil
                throw ServiceError.remoteTokenRefused
            }
            access = known
        } else {
            try countCheck()
            access = try await opener.checkCloud(digest)
            let at = now()
            checked = checked.filter { $0.value.expiresAt > at }
            if checked.count >= CloudListener.checkedTokens,
                let oldest = checked.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key
            {
                checked[oldest] = nil
            }
            checked[digest] = access
        }
        return Caller(key: "grant:" + access.grant.rawValue, credential: .cloud(digest), token: digest)
    }

    // A revoked or ended grant's access tokens are forgotten with osmatesd's next state.
    public func keepGrants(_ grants: Set<CloudGrantID>) {
        checked = checked.filter { grants.contains($0.value.grant) }
    }

    public func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply {
        if let refusal = screen(head) {
            return .answer(refusal)
        }
        guard !draining else { return .answer(HTTPAnswer(status: 503)) }
        guard let secret = rules.bearer(head) else {
            return .answer(rules.unauthorized(refused: false))
        }
        let caller: Caller
        do {
            caller = try await self.caller(of: secret)
        } catch {
            return .answer(answer(for: error))
        }
        switch head.method {
        case "POST":
            switch StreamableHTTPExchange.post(head, body: body) {
            case .failure(let answer): return .answer(answer)
            case .success(let post): return await respond(to: post, caller: caller, peer: peer)
            }
        case "GET":
            switch StreamableHTTPExchange.sessionRequest(head) {
            case .failure(let answer): return .answer(answer)
            case .success(let id):
                do {
                    let session = try await legacySession(id, caller: caller, peer: peer)
                    activity()
                    return .stream(await session.openStream().reply)
                } catch {
                    return .answer(answer(for: error))
                }
            }
        default:
            switch StreamableHTTPExchange.sessionRequest(head) {
            case .failure(let answer): return .answer(answer)
            case .success(let id):
                do {
                    let session = try await legacySession(id, caller: caller, peer: peer)
                    activity()
                    forget(session)
                    await session.end(telling: true)
                    return .answer(HTTPAnswer(status: 200))
                } catch {
                    return .answer(answer(for: error))
                }
            }
        }
    }

    private func respond(to post: StreamableHTTPExchange.Post, caller: Caller, peer: String) async -> HTTPReply {
        let reportedName =
            post.message["params"]?["clientInfo"]?["name"]?.stringValue
            ?? post.message["params"]?["_meta"]?["io.modelcontextprotocol/clientInfo"]?["name"]?.stringValue
        do {
            switch (post.era, post.kind) {
            case (.modern, .request(let id, _)):
                let session = try await modernSession(caller: caller, peer: peer, reportedName: reportedName)
                activity()
                return .stream(await session.request(post, id: id).reply)
            case (.modern, _):
                // Nothing to route without a protocol session, but the token is checked as for a request.
                _ = try await modernSession(caller: caller, peer: peer, reportedName: reportedName)
                return .answer(.accepted)
            case (.legacy, .request(let id, "initialize")):
                let mcpSession = StreamableHTTPExchange.newSessionID()
                let link = try await open(
                    RemoteAgentHello(
                        credential: caller.credential, era: .legacy, address: peer, reportedName: reportedName))
                guard !draining else {
                    await link.close()
                    return .answer(HTTPAnswer(status: 503))
                }
                let session = RemoteMCPSession(
                    link: link, era: .legacy, key: caller.key, mcpSession: mcpSession, address: peer, prefix: prefix,
                    makeServer: makeServer)
                legacy[mcpSession] = session
                activity()
                let fields = [HTTPField(StreamableHTTPExchange.sessionField, mcpSession)]
                return .stream(await session.request(post, id: id, fields: fields).reply)
            case (.legacy, let kind):
                guard let id = post.session else { return .answer(StreamableHTTPExchange.sessionNeeded) }
                let session = try await legacySession(id, caller: caller, peer: peer)
                activity()
                switch kind {
                case .request(let request, _): return .stream(await session.request(post, id: request).reply)
                case .notification: await session.notify(post)
                case .response: break
                }
                return .answer(.accepted)
            case (.stdio, _):
                // Only a paired Mac's command speaks lines; HTTP's exchange never names it.
                return .answer(HTTPAnswer(status: 400))
            }
        } catch {
            return .answer(answer(for: error, id: post.requestID))
        }
    }

    private func modernSession(caller: Caller, peer: String, reportedName: String?) async throws -> RemoteMCPSession {
        let key = caller.key
        if let session = modern[key] { return try await live(session) }
        if let pending = opening[key] { return try await live(pending.value) }
        let task = Task {
            let link = try await self.open(
                RemoteAgentHello(
                    credential: caller.credential, era: .modern, address: peer, reportedName: reportedName))
            return try await self.adopt(
                RemoteMCPSession(
                    link: link, era: .modern, key: key, mcpSession: nil, address: peer, prefix: prefix,
                    makeServer: makeServer))
        }
        opening[key] = task
        defer { opening[key] = nil }
        return try await task.value
    }

    // A session opened while the helper drains is left to osmatesd, which keeps it for the next helper.
    private func adopt(_ session: RemoteMCPSession) async throws -> RemoteMCPSession {
        guard !draining else {
            await session.link.close()
            throw Draining()
        }
        modern[session.key] = session
        return session
    }

    // Taken back once, by the first request of the token that opened it; requests that come meanwhile wait for it.
    private func legacySession(_ id: String, caller: Caller, peer: String) async throws -> RemoteMCPSession {
        while true {
            if let session = legacy[id] {
                guard session.key == caller.key else { try await unknownSession(caller) }
                return try await live(session)
            }
            if let pending = restoring[id] {
                restorationWaiters += 1
                defer { restorationWaiters -= 1 }
                do {
                    try await pending.value
                } catch ServiceError.remoteTokenRefused, is UnknownSession {
                    // Another request's token, refused or not the session's: this one's is checked on its own.
                }
                continue
            }
            guard let kept = detached[id] else { try await unknownSession(caller) }
            let task = Task { try await self.restore(kept, as: id, caller: caller, peer: peer) }
            restoring[id] = task
            try await task.value
        }
    }

    private func restore(_ kept: RemoteDetachedSession, as id: String, caller: Caller, peer: String) async throws {
        defer { restoring[id] = nil }
        let link: any RemoteSessionLink
        do {
            link = try await open(
                RemoteAgentHello(credential: caller.credential, era: .legacy, resuming: kept.id, address: peer))
        } catch ServiceError.remoteUnavailable {
            // Ended, Local off, or another token's: osmatesd's next state drops it only if it ended.
            throw UnknownSession()
        }
        detached[id] = nil
        guard !draining else {
            await link.close()
            throw Draining()
        }
        let session = RemoteMCPSession(
            link: link, era: .legacy, key: caller.key, mcpSession: id, address: peer, prefix: prefix,
            makeServer: makeServer)
        if let data = kept.handoff, let handoff = try? MCPHandoff.decode(data) {
            await session.resume(handoff)
        }
        legacy[id] = session
    }

    // A session whose token expired ends at its next request, which gets 401 as a new session with that token would.
    private func live(_ session: RemoteMCPSession) async throws -> RemoteMCPSession {
        guard session.hasExpired(at: now()) else { return session }
        forget(session)
        await session.end(telling: true)
        throw ServiceError.remoteTokenRefused
    }

    private func forget(_ session: RemoteMCPSession) {
        if let id = session.mcpSession {
            if legacy[id] === session {
                legacy[id] = nil
            }
        } else if modern[session.key] === session {
            modern[session.key] = nil
        }
    }

    // A session revoked or expired is gone from here, so osmatesd tells 401 from 404 (ADR-0150 point 7).
    private func unknownSession(_ caller: Caller) async throws -> Never {
        try countCheck()
        switch caller.credential {
        case .cloud(let token): _ = try await opener.checkCloud(token)
        default: try await opener.check(caller.token)
        }
        throw UnknownSession()
    }

    private func open(_ hello: RemoteAgentHello) async throws -> any RemoteSessionLink {
        try countCheck()
        return try await opener.open(hello)
    }

    // Tokens no session holds yet reach osmatesd at a bounded rate.
    private func countCheck() throws {
        let second = Int64(Date.now.timeIntervalSince1970)
        if checks.second != second {
            checks = (second, 0)
        }
        checks.count += 1
        guard checks.count <= limits.checksPerSecond else { throw Busy() }
    }

    private static let internalError = -32603

    private struct UnknownSession: Error {}
    private struct Busy: Error {}
    private struct Draining: Error {}

    private func answer(for error: any Error, id: JSONValue? = nil) -> HTTPAnswer {
        switch error {
        case is UnknownSession:
            return StreamableHTTPExchange.unknownSession
        case is Busy:
            return HTTPAnswer(status: 429, fields: [HTTPField("Retry-After", "1")])
        case is Draining:
            return HTTPAnswer(status: 503)
        case ServiceError.remoteTokenRefused:
            return rules.unauthorized(refused: true)
        case let error as ServiceError:
            return .error(503, Self.internalError, String(describing: error), id: id)
        default:
            Self.logger.error("A remote session could not open: \(String(describing: error), privacy: .public)")
            return .error(503, Self.internalError, "osmatesd did not answer.", id: id)
        }
    }

    // MARK: - The helper's

    // A session opened after osmatesd's state of `sequence` is not in it yet.
    public func keep(open: Set<RemoteSessionID>, detached kept: [RemoteDetachedSession], sequence: UInt64) async {
        for (token, session) in modern where await session.ended(given: open, at: sequence) {
            modern[token] = nil
            await session.end(telling: false)
        }
        for (id, session) in legacy where await session.ended(given: open, at: sequence) {
            legacy[id] = nil
            await session.end(telling: false)
        }
        var waiting: [String: RemoteDetachedSession] = [:]
        for session in kept {
            if let id = session.mcpSession, legacy[id] == nil, open.contains(session.id), takes(session.credential) {
                waiting[id] = session
            }
        }
        detached = waiting
    }

    // Local's sessions are tokens', the Funnel name's cloud clients'.
    private nonisolated func takes(_ credential: RemoteCredentialID) -> Bool {
        switch (rules.credentials, credential) {
        case (.tokens, .token), (.cloud, .cloud): true
        default: false
        }
    }

    public func sweep() async {
        let (instant, date) = (ContinuousClock.now, now())
        for (token, session) in modern {
            let idle = await session.isIdle(for: limits.idle, at: instant)
            guard idle || session.hasExpired(at: date) else { continue }
            modern[token] = nil
            await session.end(telling: true)
        }
        for (id, session) in legacy {
            let idle = await session.isIdle(for: limits.idle, at: instant)
            guard idle || session.hasExpired(at: date) else { continue }
            legacy[id] = nil
            await session.end(telling: true)
        }
    }

    public func drain() async -> [RemoteDetachedSession] {
        draining = true
        let sessions = Array(modern.values) + Array(legacy.values)
        modern = [:]
        legacy = [:]
        var handed = Array(detached.values)
        detached = [:]
        for session in sessions {
            if let detached = await session.drain() {
                handed.append(detached)
            }
        }
        return handed
    }

    public func closeAll() async {
        let sessions = Array(modern.values) + Array(legacy.values)
        modern = [:]
        legacy = [:]
        detached = [:]
        for session in sessions {
            await session.end(telling: false)
        }
    }

    public var sessionCount: Int { modern.count + legacy.count }
}

extension StreamableHTTPExchange.Post {
    var requestID: JSONValue? {
        if case .request(let id, _) = kind { id } else { nil }
    }
}
