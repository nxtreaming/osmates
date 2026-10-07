/// A failure of the XPC transport itself, as opposed to a `ServiceError` reported by the daemon.
public enum XPCTransportError: Error, Sendable, Equatable {
    case connectionFailed(String)
    case transportFailed(String)
    case malformedMessage(String)
    case incompatibleVersion(Int?)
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
        case .incompatibleVersion(let version):
            "The other process speaks protocol version \(version.map(String.init) ?? "unknown"); restart OSMates."
        case .unexpectedReply(let detail):
            "Unexpected reply from osmatesd: \(detail)"
        case .rejected(let reason):
            "osmatesd rejected the request: \(reason)"
        }
    }
}
