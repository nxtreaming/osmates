import Foundation
import OSMatesApplication
import OSMatesContracts
import Synchronization
import XPC

extension XPCSession {
    // The reply dictionary is not Sendable, so it is decoded on XPC's queue and only the decoded reply crosses back
    // to the caller. A process of another build answers with the bootstrap's otherBuild before it reads the body
    // (ADR-0093 point 3).
    // `cancellable` for a request that changes nothing: a cancelled caller stops waiting and the reply is dropped. One
    // that changes something is waited for, so that the next request comes after it.
    func request<Reply: Decodable & Sendable>(
        _ body: some Encodable,
        replyType: Reply.Type,
        attachment: XPCObject? = nil,
        build: String,
        cancellable: Bool = false
    ) async throws -> (reply: Reply, attachment: XPCObject?) {
        let message = try MessageEnvelope.request(body, attachment: attachment?.object, build: build)
        return try await send(message, cancellable: cancellable) { dictionary in
            switch MessageEnvelope.peek(dictionary, build: build) {
            case .ours:
                let decoded = try MessageEnvelope.decode(Reply.self, from: dictionary)
                return (decoded.body, decoded.attachment.map(XPCObject.init))
            case .bootstrap:
                throw BootstrapMessages.failure(of: dictionary)
            case .otherBuild(let other):
                throw XPCTransportError.malformedMessage("the reply is of another build, \(other)")
            }
        }
    }

    // A message of the bootstrap, whose reply is one too.
    func bootstrap<Reply: Sendable>(
        _ message: XPCDictionary, _ decode: @escaping @Sendable (XPCDictionary) throws -> Reply
    )
        async throws -> Reply
    {
        try await send(message, cancellable: false, decode)
    }

    private func send<Reply: Sendable>(
        _ message: XPCDictionary, cancellable: Bool, _ decode: @escaping @Sendable (XPCDictionary) throws -> Reply
    )
        async throws -> Reply
    {
        let waiting = WaitingReply<Reply>()
        let send = { (continuation: CheckedContinuation<Reply, any Error>) in
            guard waiting.wait(continuation) else { return }
            self.send(message: message) { reply in
                waiting.answer(
                    Result {
                        switch reply {
                        case .success(let dictionary):
                            return try decode(dictionary)
                        case .failure(let error):
                            throw XPCTransportError.transportFailed(String(describing: error))
                        }
                    })
            }
        }
        guard cancellable else {
            return try await withCheckedThrowingContinuation(send)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation(send)
        } onCancel: {
            waiting.answer(.failure(CancellationError()))
        }
    }
}

// Resumes its caller once: with the reply, or with CancellationError first and the late reply dropped.
private final class WaitingReply<Reply: Sendable>: Sendable {
    private enum State {
        case before
        case waiting(CheckedContinuation<Reply, any Error>)
        case answered
    }

    private let state = Mutex(State.before)

    // False when the caller was cancelled before it waited, which answered it already.
    func wait(_ continuation: CheckedContinuation<Reply, any Error>) -> Bool {
        let answered = state.withLock { state in
            guard case .before = state else { return true }
            state = .waiting(continuation)
            return false
        }
        if answered {
            continuation.resume(throwing: CancellationError())
        }
        return !answered
    }

    func answer(_ result: Result<Reply, any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Reply, any Error>? in
            defer { state = .answered }
            if case .waiting(let continuation) = state { return continuation }
            return nil
        }
        continuation?.resume(with: result)
    }
}

extension BootstrapMessages {
    // What a bootstrap reply to another request says: the other build, or a refusal.
    static func failure(of dictionary: XPCDictionary) -> any Error {
        switch name(of: dictionary).flatMap(UpdateBootstrap.Message.init) {
        case .otherBuild:
            guard let identity = identity(from: dictionary) else {
                return XPCTransportError.malformedMessage("otherBuild names no identity")
            }
            return ServiceError.otherBuild(identity)
        case .refused:
            let reason: String? = dictionary[Key.reason]
            return XPCTransportError.rejected(reason ?? "refused")
        default:
            return XPCTransportError.malformedMessage("an unexpected bootstrap reply, \(name(of: dictionary) ?? "")")
        }
    }
}

// A received message whose reply is sent later, from the task that handles it.
struct PendingReply: @unchecked Sendable {
    // Sendable because the received dictionary is never mutated, and XPC allows a reply to be sent from any
    // thread with `XPCDictionary.reply(_:)`.
    let message: XPCDictionary
}

// An XPC object that travels with a message, such as a serialised vmnet network or a file descriptor.
public struct XPCObject: @unchecked Sendable {
    // Sendable because XPC objects are reference-counted and safe to read from any thread, and this one is
    // never mutated after it is made or received.
    public let object: xpc_object_t

    init(_ object: xpc_object_t) {
        self.object = object
    }
}
