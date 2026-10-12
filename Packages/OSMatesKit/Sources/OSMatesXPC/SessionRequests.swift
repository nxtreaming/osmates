import Foundation
import XPC

extension XPCSession {
    // The reply dictionary is not Sendable, so it is decoded on XPC's queue and only the decoded reply crosses back
    // to the caller.
    func request<Reply: Decodable & Sendable>(
        _ body: some Encodable,
        replyType: Reply.Type,
        attachment: XPCObject? = nil
    ) async throws -> (reply: Reply, attachment: XPCObject?) {
        let message = try MessageEnvelope.encode(body, attachment: attachment?.object)
        let result: Result<(Reply, XPCObject?), any Error> = await withCheckedContinuation { continuation in
            send(message: message) { reply in
                continuation.resume(
                    returning: Result {
                        switch reply {
                        case .success(let dictionary):
                            let decoded = try MessageEnvelope.decode(Reply.self, from: dictionary)
                            return (decoded.body, decoded.attachment.map(XPCObject.init))
                        case .failure(let error):
                            throw XPCTransportError.transportFailed(String(describing: error))
                        }
                    })
            }
        }
        return try result.get()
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
