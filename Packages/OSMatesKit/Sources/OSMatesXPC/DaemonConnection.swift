import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import XPC
import os

// A connection to `osmatesd` on the Mach service of the caller's program. It only connects to osmatesd signed by the
// caller's team.
//
// launchd starts the daemon on the first message if it is registered and not running. An XPC session ends for
// good when the daemon exits, so the connection reports each lost session on `interruptions` and opens a new
// session for the next message, which starts the daemon again. An opening request, such as `osmates mcp`'s agent
// session, goes first on every session, and the other messages wait for its answer (ADR-0077 point 1).
public actor DaemonConnection {
    struct Response: Sendable {
        var reply: DaemonReply
        var attachment: XPCObject?
    }

    // A reply may carry an attachment, such as a stream's socket.
    typealias RequestHandler = @Sendable (WorkerRequest) async -> (WorkerReply, XPCObject?)

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "xpc")

    // Yields once for every session that ended while the connection was in use, for example because the daemon
    // exited. Finishes when the connection is released.
    public nonisolated let interruptions: AsyncStream<Void>

    private let machServiceName: String
    private let opening: (@Sendable () -> DaemonRequest)?
    private let interruptionContinuation: AsyncStream<Void>.Continuation
    private var current: XPCSession?
    private var opened: Task<Void, any Error>?
    // Counts sessions, so that a late cancellation of an old session does not discard its successor.
    private var generation = 0
    private var requestHandler: RequestHandler?

    // The first message opens the session.
    // `opening` is made again for every session, so that it says what is known by then.
    public init(role: PeerRole, opening: (@Sendable () -> DaemonRequest)? = nil) {
        machServiceName = role.machServiceName
        self.opening = opening
        (interruptions, interruptionContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // Each program's connection, for clients that name no contract.
    public static func app() -> DaemonConnection { DaemonConnection(role: .app) }
    public static func commandLine() -> DaemonConnection { DaemonConnection(role: .commandLine) }
    public static func worker() -> DaemonConnection { DaemonConnection(role: .worker) }

    // `osmates mcp`'s: each session opens as its agent session first.
    public static func agentSession(_ hello: @escaping @Sendable () -> AgentSessionHello) -> DaemonConnection {
        DaemonConnection(role: .commandLine) { .openAgentSession(hello()) }
    }

    deinit {
        current?.cancel(reason: "The connection was released.")
        interruptionContinuation.finish()
    }

    // The current session, or a new one when the previous session ended.
    private func session() throws -> XPCSession {
        if let current { return current }
        generation += 1
        let generation = generation
        let session: XPCSession
        do {
            session = try XPCSession(
                machService: machServiceName,
                requirement: .isFromSameTeam(andMatchesSigningIdentifier: DaemonContract.daemonIdentifier),
                incomingMessageHandler: { [weak self] (message: XPCDictionary) -> XPCDictionary? in
                    let request = Result { try MessageEnvelope.decode(WorkerRequest.self, from: message).body }
                    let pending = PendingReply(message: message)
                    // At the vCPUs' QoS, or a guest that fills the Mac holds up its worker's answers (ADR-0070).
                    Task(priority: .userInitiated) { await self?.respond(to: request, replyingTo: pending) }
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
        opened = opening.map { make in
            let opening = make()
            return Task {
                let (reply, _) = try await session.request(opening, replyType: DaemonReply.self)
                switch reply {
                case .failure(let error): throw error
                case .rejected(let reason): throw XPCTransportError.rejected(reason)
                default: break
                }
            }
        }
        return session
    }

    private func sessionEnded(_ ended: Int) {
        guard ended == generation, current != nil else { return }
        current = nil
        opened = nil
        interruptionContinuation.yield()
    }

    // A session whose opening request failed is given up, so that the next message tries again.
    private func openedSession() async throws -> XPCSession {
        let session = try session()
        guard let opened else { return session }
        do {
            try await opened.value
        } catch {
            if current === session {
                current = nil
                self.opened = nil
                session.cancel(reason: "The opening request failed.")
            }
            throw error
        }
        return session
    }

    func send(_ request: DaemonRequest, attachment: XPCObject? = nil) async throws -> Response {
        let (reply, attachment) = try await openedSession().request(
            request, replyType: DaemonReply.self, attachment: attachment)
        switch reply {
        case .failure(let error):
            throw error
        case .rejected(let reason):
            throw XPCTransportError.rejected(reason)
        default:
            return Response(reply: reply, attachment: attachment)
        }
    }

    // Answers the requests that `osmatesd` sends on this connection, which a worker serves for its machine.
    // Without a handler, such requests are rejected.
    func handleRequests(with handler: @escaping RequestHandler) {
        requestHandler = handler
    }

    private func respond(to request: Result<WorkerRequest, any Error>, replyingTo pending: PendingReply) async {
        let reply: WorkerReply
        var attachment: XPCObject?
        switch (request, requestHandler) {
        case (.success(let request), let handler?):
            (reply, attachment) = await handler(request)
        case (.success, nil):
            reply = .rejected("This process does not serve requests from osmatesd.")
        case (.failure(let error), _):
            reply = .rejected(String(describing: error))
        }
        do {
            pending.message.reply(try MessageEnvelope.encode(reply, attachment: attachment?.object))
        } catch {
            Self.logger.error("Cannot encode a reply: \(String(describing: error), privacy: .public)")
        }
    }
}
