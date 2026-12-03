import OSMatesApplication

// A failure of the XPC transport itself, as opposed to a `ServiceError` reported by the daemon.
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
            "The connection to osmatesd ended before it answered (\(detail)), so what was asked may have been done; "
                + "check before asking again."
        case .malformedMessage(let detail):
            "Malformed message: \(detail)"
        case .unexpectedReply(let detail):
            "Unexpected reply from osmatesd: \(detail)"
        case .rejected(let reason):
            "osmatesd rejected the request: \(reason)"
        }
    }
}

// A session that could not be made never reached osmatesd (xpc_session_create_mach_service(3)); one that failed after
// may have delivered the request, as RetryRule has it, so it keeps its own words and no code.
extension XPCTransportError: ServiceErrorConvertible {
    public var serviceError: ServiceError? {
        switch self {
        case .connectionFailed(let detail): .serviceUnreachable(detail)
        case .transportFailed, .malformedMessage, .unexpectedReply, .rejected: nil
        }
    }
}
