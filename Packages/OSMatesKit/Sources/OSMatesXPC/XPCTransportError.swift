/// A failure of the XPC transport itself, as opposed to a `ServiceError` reported by the daemon.
public enum XPCTransportError: Error, Sendable, Equatable {
    case connectionFailed(String)
    case transportFailed(String)
    case malformedMessage(String)
    case unexpectedReply(String)
    case rejected(String)
}

extension XPCTransportError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .connectionFailed(let detail):
            "Cannot connect to osmatesd: \(detail)"
        case .transportFailed(let detail):
            "The connection to osmatesd failed: \(detail)"
        case .malformedMessage(let detail):
            "Malformed message: \(detail)"
        case .unexpectedReply(let detail):
            "Unexpected reply from osmatesd: \(detail)"
        case .rejected(let reason):
            "osmatesd rejected the request: \(reason)"
        }
    }
}
