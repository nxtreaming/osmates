import OSMatesApplication
import OSMatesContracts
import XPC

/// A connection to `osmatesd`. It only connects to a daemon signed by the caller's team.
///
/// launchd starts the daemon on the first message if it is registered and not running.
public final class DaemonConnection: Sendable {
    /// A reply and the XPC object that travelled with it.
    struct Response: Sendable {
        var reply: DaemonReply
        var attachment: XPCObject?
    }

    private let session: XPCSession

    public init(machServiceName: String = DaemonContract.machServiceName) throws {
        do {
            session = try XPCSession(machService: machServiceName, requirement: .isFromSameTeam())
        } catch {
            throw XPCTransportError.connectionFailed(String(describing: error))
        }
    }

    deinit {
        session.cancel(reason: "The connection was released.")
    }

    func send(_ request: DaemonRequest) async throws -> Response {
        let message = try MessageEnvelope.encode(request)
        // The reply dictionary is not Sendable, so it is decoded on XPC's queue and only the decoded,
        // Sendable response crosses back to the caller.
        let result: Result<Response, any Error> = await withCheckedContinuation { continuation in
            session.send(message: message) { reply in
                continuation.resume(returning: Self.decode(reply))
            }
        }
        let response = try result.get()
        switch response.reply {
        case .failure(let error):
            throw error
        case .rejected(let reason):
            throw XPCTransportError.rejected(reason)
        default:
            return response
        }
    }

    private static func decode(_ reply: Result<XPCDictionary, XPCRichError>) -> Result<Response, any Error> {
        switch reply {
        case .success(let dictionary):
            Result {
                let decoded = try MessageEnvelope.decode(DaemonReply.self, from: dictionary)
                return Response(reply: decoded.body, attachment: decoded.attachment.map(XPCObject.init))
            }
        case .failure(let error):
            .failure(XPCTransportError.transportFailed(String(describing: error)))
        }
    }
}

/// An XPC object received with a message, such as a serialised vmnet network.
public struct XPCObject: @unchecked Sendable {
    // Sendable because XPC objects are reference-counted and safe to read from any thread, and this one is
    // never mutated after it is received.
    public let object: xpc_object_t

    init(_ object: xpc_object_t) {
        self.object = object
    }
}
