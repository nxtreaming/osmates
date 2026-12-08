import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import XPC
import os

// A connection to `osmatesd` on the Mach service of the caller's program. Each end requires the other's team and signing
// identifier of its running process, which an update's deletion of the bundle leaves (ADR-0093 point 11).
//
// launchd starts the daemon on the first message if it is registered and not running. An XPC session ends for
// good when the daemon exits, so the connection reports each lost session on `interruptions` and opens a new
// session for the next message, which starts the daemon again. An opening request, such as `osmates mcp`'s agent
// session, goes first on every session, and the other messages wait for its answer, up to `openingLimit` (ADR-0077
// point 1). Every message carries this process's build; an osmatesd of another build answers it with the bootstrap's
// otherBuild (ADR-0093).
public actor DaemonConnection {
    struct Response: Sendable {
        var reply: DaemonReply
        var attachment: XPCObject?
    }

    // A request may carry an attachment, as a shared network's serialisation, and a reply one, as a stream's socket.
    typealias RequestHandler = @Sendable (WorkerRequest, XPCObject?) async -> (WorkerReply, XPCObject?)
    // A worker of another build ends its machine this way when osmatesd asks (ADR-0093 point 14).
    typealias EndHandler = @Sendable (QuitWay) async throws -> Void

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "xpc")
    // An app that finishes an update meets an unregistered LaunchAgent for a moment (ADR-0093 point 9).
    static let lookupRetry = (every: Duration.milliseconds(500), within: Duration.seconds(10))
    // launchd says nothing of the order in which it loads two agents at a login (ADR-0123 point 5).
    static let loginLookupRetry = (every: Duration.seconds(1), within: Duration.seconds(30))
    // osmatesd that answered restarting ends with this session; the next one starts.
    static let restartPause = Duration.milliseconds(500)
    // An opening osmatesd leaves unanswered, as when launchd cannot spawn it, would hold every message of the session.
    static let openingLimit = Duration.seconds(10)

    // Yields once for every session that ended while the connection was in use, for example because the daemon
    // exited. Finishes when the connection is released.
    public nonisolated let interruptions: AsyncStream<Void>
    public nonisolated let build: String

    private let machServiceName: String
    private let opening: (@Sendable () -> DaemonRequest)?
    // Each opening's reply, such as the remote session osmatesd opened or gave back (ADR-0150).
    private let openingReply: (@Sendable (DaemonReply) -> Void)?
    private let retriesLookup: Bool
    private let lookupRetry: (every: Duration, within: Duration)
    private let interruptionContinuation: AsyncStream<Void>.Continuation
    private var current: XPCSession?
    private var opened: Task<Void, any Error>?
    // Counts sessions, so that a late cancellation of an old session does not discard its successor, and the messages
    // sent on the current one.
    private var generation = 0
    private var sentOnSession = 0
    private var requestHandler: RequestHandler?
    private var endHandler: EndHandler?

    // The first message opens the session; `opening` is made again for every session, so that it says what is known
    // by then. `build` is this process's signature.
    public init(
        role: PeerRole, build: String, opening: (@Sendable () -> DaemonRequest)? = nil, retryingLookup: Bool = false
    ) {
        self.init(
            machServiceName: role.machServiceName, build: build, opening: opening, retryingLookup: retryingLookup)
    }

    init(
        machServiceName: String, build: String, opening: (@Sendable () -> DaemonRequest)? = nil,
        opened: (@Sendable (DaemonReply) -> Void)? = nil, retryingLookup: Bool = false,
        lookupRetry: (every: Duration, within: Duration) = DaemonConnection.lookupRetry
    ) {
        self.machServiceName = machServiceName
        self.build = build
        self.opening = opening
        openingReply = opened
        retriesLookup = retryingLookup
        self.lookupRetry = lookupRetry
        (interruptions, interruptionContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // Each program's connection, for clients that name no contract.
    public static func app(build: String, retryingLookup: Bool = false) -> DaemonConnection {
        DaemonConnection(role: .app, build: build, retryingLookup: retryingLookup)
    }

    public static func commandLine(build: String) -> DaemonConnection {
        DaemonConnection(role: .commandLine, build: build)
    }

    public static func worker(build: String) -> DaemonConnection {
        DaemonConnection(role: .worker, build: build)
    }

    // The login job's, whose one request asks osmatesd to start the machines set to start at login.
    public static func login(build: String) -> DaemonConnection {
        DaemonConnection(
            machServiceName: PeerRole.login.machServiceName, build: build, retryingLookup: true,
            lookupRetry: loginLookupRetry)
    }

    public func startAtLogin() async throws {
        let reply = try await send(.startAtLogin).reply
        guard case .done = reply else { throw XPCTransportError.unexpectedReply("startAtLogin") }
    }

    // `osmates mcp`'s and `osmates agent`'s: each session opens as its agent session first.
    public static func agentSession(build: String, _ hello: @escaping @Sendable () -> AgentSessionHello)
        -> DaemonConnection
    {
        DaemonConnection(role: .commandLine, build: build) { .openAgentSession(hello()) }
    }

    // osmates-remoted's own: its settings, and the sessions it hands back (ADR-0150 point 3).
    public static func remoteHelper(build: String) -> DaemonConnection {
        DaemonConnection(role: .remote, build: build)
    }

    // Every new XPC session opens it again, taking back the session `hello` names.
    public static func remoteAgentSession(
        build: String, _ hello: @escaping @Sendable () -> RemoteAgentHello,
        opened: @escaping @Sendable (RemoteAgentSession) -> Void
    ) -> DaemonConnection {
        DaemonConnection(
            machServiceName: PeerRole.remote.machServiceName, build: build,
            opening: { .openRemoteAgentSession(hello()) },
            opened: { reply in
                if case .remoteAgentSession(let session) = reply { opened(session) }
            })
    }

    deinit {
        current?.cancel(reason: "The connection was released.")
        interruptionContinuation.finish()
    }

    // The current session, or a new one when the previous session ended.
    private func session() throws -> XPCSession {
        if let current { return current }
        generation += 1
        sentOnSession = 0
        let generation = generation
        let build = build
        let session: XPCSession
        do {
            session = try XPCSession(
                machService: machServiceName,
                requirement: PeerRequirements.process(signingIdentifier: DaemonContract.daemonIdentifier),
                incomingMessageHandler: { [weak self] (message: XPCDictionary) -> XPCDictionary? in
                    let pending = PendingReply(message: message)
                    switch MessageEnvelope.peek(message, build: build) {
                    case .ours:
                        let request = Result {
                            let decoded = try MessageEnvelope.decode(WorkerRequest.self, from: message)
                            return ReceivedRequest(
                                request: decoded.body, attachment: decoded.attachment.map(XPCObject.init))
                        }
                        let seq = MessageEnvelope.seq(of: message)
                        // At the vCPUs' QoS, or a guest that fills the Mac holds up its worker's answers (ADR-0070).
                        Task(priority: .userInitiated) {
                            await AuditContext.$seq.withValue(seq) {
                                await self?.respond(to: request, replyingTo: pending)
                            }
                        }
                    case .bootstrap(let name) where name == UpdateBootstrap.Message.end.rawValue:
                        let way = BootstrapMessages.way(from: message)
                        Task(priority: .userInitiated) { await self?.end(way, replyingTo: pending) }
                    case .bootstrap(let name):
                        message.reply(BootstrapMessages.refused("This process takes no \(name).", build: build))
                    case .otherBuild(let other):
                        message.reply(
                            BootstrapMessages.refused(
                                "This worker is another build than osmatesd's \(other).", build: build))
                    }
                    return nil
                },
                cancellationHandler: { [weak self] _ in
                    Task { await self?.sessionEnded(generation) }
                }
            )
        } catch {
            throw XPCTransportError.connectionFailed(String(describing: error))
        }
        current = session
        let handler = openingReply
        opened = opening.map { make in
            let opening = make()
            return Task {
                let reply = try await Self.answered(within: Self.openingLimit) {
                    try await session.request(opening, replyType: DaemonReply.self, build: build).reply
                }
                switch reply {
                case .failure(let error): throw error
                case .rejected(let reason): throw XPCTransportError.rejected(reason)
                default: handler?(reply)
                }
            }
        }
        return session
    }

    // Unreachable, as the messages that waited for the opening were never sent; dropping the session ends the request.
    static func answered(
        within limit: Duration, _ request: @escaping @Sendable () async throws -> DaemonReply
    ) async throws -> DaemonReply {
        do {
            return try await withDeadline(limit, operation: request)
        } catch is DeadlineExceeded {
            throw ServiceError.serviceUnreachable("it did not answer within \(limit.spoken)")
        }
    }

    private func sessionEnded(_ ended: Int) {
        guard ended == generation, current != nil else { return }
        current = nil
        opened = nil
        interruptionContinuation.yield()
    }

    // A session whose opening request failed is given up, so that the next message tries again.
    private func openedSession() async throws -> (session: XPCSession, isFirst: Bool) {
        let session = try session()
        sentOnSession += 1
        let isFirst = sentOnSession == 1
        guard let opened else { return (session, isFirst) }
        do {
            try await opened.value
        } catch {
            drop(session, because: "The opening request failed.")
            throw error
        }
        return (session, isFirst)
    }

    private func drop(_ session: XPCSession, because reason: String) {
        guard current === session else { return }
        current = nil
        opened = nil
        session.cancel(reason: reason)
    }

    private func retrying<Result: Sendable>(
        repeatable: Bool, _ attempt: (XPCSession) async throws -> Result
    ) async throws -> Result {
        var rule = RetryRule(
            retriesLookup: retriesLookup, lookup: lookupRetry, restartPause: Self.restartPause, repeatable: repeatable)
        while true {
            var opened: (session: XPCSession, isFirst: Bool)?
            do {
                let session = try await openedSession()
                opened = session
                return try await attempt(session.session)
            } catch {
                guard let pause = rule.retry(after: error, isFirst: opened?.isFirst ?? true) else { throw error }
                if let session = opened?.session {
                    drop(session, because: "The session failed: \(error)")
                }
                try await Task.sleep(for: pause)
            }
        }
    }

    func send(_ request: DaemonRequest, attachment: XPCObject? = nil) async throws -> Response {
        let build = build
        let (reply, attachment) = try await retrying(repeatable: request.isReadOnly) { session in
            try await session.request(
                request, replyType: DaemonReply.self, attachment: attachment, build: build,
                cancellable: request.isReadOnly)
        }
        switch reply {
        case .failure(let error):
            throw error
        case .rejected(let reason):
            throw XPCTransportError.rejected(reason)
        default:
            return Response(reply: reply, attachment: attachment)
        }
    }

    // Opens the session now, for its opening's reply.
    public func open() async throws {
        try await retrying(repeatable: true) { _ in }
    }

    // Ends the session now; a later message opens a new one.
    public func close() {
        current?.cancel(reason: "The connection was closed.")
        current = nil
        opened = nil
    }

    // A request of the bootstrap, which any build of osmatesd reads.
    func sendBootstrap<Reply: Sendable>(
        _ make: @escaping @Sendable () -> XPCDictionaryBox,
        _ decode: @escaping @Sendable (XPCDictionary) throws -> Reply
    ) async throws -> Reply {
        try await retrying(repeatable: true) { session in try await session.bootstrap(make().dictionary, decode) }
    }

    // Answers the requests that `osmatesd` sends on this connection, which a worker serves for its machine.
    // Without a handler, such requests are rejected.
    func handleRequests(with handler: @escaping RequestHandler) {
        requestHandler = handler
    }

    func handleEnd(with handler: EndHandler?) {
        endHandler = handler
    }

    private func respond(to request: Result<ReceivedRequest, any Error>, replyingTo pending: PendingReply) async {
        let name = (try? request.get().request.caseName) ?? "undecodable"
        let interval = inputPathSignposter.beginInterval(
            "request", id: inputPathSignposter.makeSignpostID(), "\(name, privacy: .public)")
        defer { inputPathSignposter.endInterval("request", interval) }
        let reply: WorkerReply
        var attachment: XPCObject?
        switch (request, requestHandler) {
        case (.success(let received), let handler?):
            (reply, attachment) = await handler(received.request, received.attachment)
        case (.success, nil):
            reply = .rejected("This process does not serve requests from osmatesd.")
        case (.failure(let error), _):
            reply = .rejected(String(describing: error))
        }
        do {
            pending.message.reply(try MessageEnvelope.encode(reply, attachment: attachment?.object, build: build))
        } catch {
            Self.logger.error("Cannot encode a reply: \(String(describing: error), privacy: .public)")
        }
    }

    private func end(_ way: QuitWay, replyingTo pending: PendingReply) async {
        guard let endHandler else {
            return pending.message.reply(
                BootstrapMessages.refused("This worker serves osmatesd's build.", build: build))
        }
        do {
            try await endHandler(way)
            pending.message.reply(BootstrapMessages.message(.ending, build: build))
        } catch {
            let reason = (error as? ServiceError)?.description ?? String(describing: error)
            pending.message.reply(BootstrapMessages.refused(reason, build: build))
        }
    }
}

// A dictionary made in a closure that runs where it is sent, since XPCDictionary is not Sendable.
struct XPCDictionaryBox: @unchecked Sendable {
    // Sendable because the dictionary is made by the closure that returns it and only read after.
    let dictionary: XPCDictionary
}

// When a request goes once more on a new session (ADR-0093 points 5, 9 and 15).
struct RetryRule {
    let retriesLookup: Bool
    let lookup: (every: Duration, within: Duration)
    let restartPause: Duration
    // The request changes nothing, so that it may go again whether or not osmatesd took it.
    let repeatable: Bool
    private let deadline: ContinuousClock.Instant
    private var restarted = false
    private var retriedCut = false

    init(
        retriesLookup: Bool, lookup: (every: Duration, within: Duration), restartPause: Duration, repeatable: Bool
    ) {
        self.retriesLookup = retriesLookup
        self.lookup = lookup
        self.restartPause = restartPause
        self.repeatable = repeatable
        deadline = .now + lookup.within
    }

    // The pause before the next attempt, or nil to give up with the error.
    mutating func retry(after error: any Error, isFirst: Bool) -> Duration? {
        switch error {
        case ServiceError.otherBuild(let identity) where identity.phase == .restarting && !restarted:
            restarted = true
            return restartPause
        case XPCTransportError.connectionFailed where retriesLookup && ContinuousClock.now < deadline:
            return lookup.every
        case XPCTransportError.transportFailed:
            if retriesLookup, ContinuousClock.now < deadline {
                return lookup.every
            }
            // A cut reply looks like a message that never came, so only these go again.
            guard isFirst, !retriedCut, restarted || repeatable else { return nil }
            retriedCut = true
            return .zero
        default:
            return nil
        }
    }
}

// A request of osmatesd's as the worker received it.
struct ReceivedRequest: Sendable {
    let request: WorkerRequest
    let attachment: XPCObject?
}
