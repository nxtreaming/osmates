import Foundation
import OSMatesDomain

// A query a program in the guest sent the guest agent, which the agent numbered for its answer.
public struct GuestDNSQuery: Hashable, Sendable {
    public let tag: UInt32
    public let overTCP: Bool
    public let message: [UInt8]

    public init(tag: UInt32, overTCP: Bool, message: [UInt8]) {
        self.tag = tag
        self.overTCP = overTCP
        self.message = message
    }
}

// The guest agent's DNS connection, once `dns/open` switched it: the guest's queries in, their answers and the Mac's
// search domains out (ADR-0015, amended).
public protocol GuestDNSChannel: AnyObject, Sendable {
    // In the order the agent sent them; ends with the connection, and throws for what broke its protocol.
    var queries: AsyncThrowingStream<GuestDNSQuery, any Error> { get }
    // Once for each query; throws once the connection closed.
    func answer(_ query: GuestDNSQuery, with message: [UInt8]) throws
    // The names the guest's resolver searches from now on; throws once the connection closed.
    func setSearchDomains(_ domains: [String]) throws
    func close()
}

// Why no DNS connection opened.
public enum GuestDNSOpenFailure: Error, Hashable, Sendable, CustomStringConvertible {
    // An agent without `dns/open`, which updates itself to this build.
    case agentTooOld
    // The agent's reason, such as a guest without systemd-resolved.
    case refused(String)
    // A machine whose engine has no such connection.
    case unavailable

    public var description: String {
        switch self {
        case .agentTooOld: "the guest agent has no dns/open yet; it takes one when it updates itself"
        case .refused(let reason): "the guest agent refused the DNS connection: \(reason)"
        case .unavailable: "this machine's guest agent carries no DNS"
        }
    }
}
