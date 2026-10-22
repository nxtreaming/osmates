import OSMatesApplication
import OSMatesContracts
import XPC
import os

// A connection to `osmatesd`. It only connects to a daemon signed by the caller's team.
//
// launchd starts the daemon on the first message if it is registered and not running. An XPC session ends for
// good when the daemon exits, so the connection reports each lost session on `interruptions` and opens a new
// session for the next message, which starts the daemon again.
public actor DaemonConnection {
    struct Response: Sendable {
        var reply: DaemonReply
        var attachment: XPCObject?
    }

    typealias RequestHandler = @Sendable (WorkerRequest) async -> WorkerReply

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "xpc")

    // Yields once for every session that ended while the connection was in use, for example because the daemon
    // exited. Finishes when the connection is released.
    public nonisolated let interruptions: AsyncStream<Void>

    private let machServiceName: String
    private let interruptionContinuation: AsyncStream<Void>.Continuation
    private var current: XPCSession?
    // Counts sessions, so that a late cancellation of an old session does not discard its successor.
    private var generation = 0
    private var requestHandler: RequestHandler?

    // The first message opens the session.
    public init(machServiceName: String = DaemonContract.machServiceName) {
        self.machServiceName = machServiceName
        (interruptions, interruptionContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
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
                requirement: .isFromSameTeam(),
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
        return session
    }

    private func sessionEnded(_ ended: Int) {
        guard ended == generation, current != nil else { return }
        current = nil
        interruptionContinuation.yield()
    }

    func send(_ request: DaemonRequest, attachment: XPCObject? = nil) async throws -> Response {
        let (reply, attachment) = try await session().request(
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
        switch (request, requestHandler) {
        case (.success(let request), let handler?):
            reply = await handler(request)
        case (.success, nil):
            reply = .rejected("This process does not serve requests from osmatesd.")
        case (.failure(let error), _):
            reply = .rejected(String(describing: error))
        }
        do {
            pending.message.reply(try MessageEnvelope.encode(reply))
        } catch {
            Self.logger.error("Cannot encode a reply: \(String(describing: error), privacy: .public)")
        }
    }
}
