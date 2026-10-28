import Foundation
import OSMatesApplication
import OSMatesContracts
import XPC

extension XPCSession {
    // The reply dictionary is not Sendable, so it is decoded on XPC's queue and only the decoded reply crosses back
    // to the caller. A process of another build answers with the bootstrap's otherBuild before it reads the body
    // (ADR-0093 point 3).
    func request<Reply: Decodable & Sendable>(
        _ body: some Encodable,
        replyType: Reply.Type,
        attachment: XPCObject? = nil,
        build: String
    ) async throws -> (reply: Reply, attachment: XPCObject?) {
        let message = try MessageEnvelope.request(body, attachment: attachment?.object, build: build)
        return try await send(message) { dictionary in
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
        try await send(message, decode)
    }

    private func send<Reply: Sendable>(
        _ message: XPCDictionary, _ decode: @escaping @Sendable (XPCDictionary) throws -> Reply
    )
        async throws -> Reply
    {
        let result: Result<Reply, any Error> = await withCheckedContinuation { continuation in
            send(message: message) { reply in
                continuation.resume(
                    returning: Result {
                        switch reply {
                        case .success(let dictionary):
                            return try decode(dictionary)
                        case .failure(let error):
                            throw XPCTransportError.transportFailed(String(describing: error))
                        }
                    })
            }
        }
        return try result.get()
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
