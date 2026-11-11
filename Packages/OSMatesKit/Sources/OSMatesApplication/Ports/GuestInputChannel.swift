import Foundation
import OSMatesDomain

// The guest agent's input connection as an accelerated Linux machine's input reads it, once `input/open` switched it:
// Linux input events to the agent's keyboard and tablet, and the keyboard's lights back (ADR-0175).
public protocol GuestInputChannel: AnyObject, Sendable {
    // In order, each group ended by the caller's SYN_REPORT; throws once the connection closed.
    func send(_ events: [LinuxInputEvent]) throws
    // The lights the guest has on, after each change it reported; ends with the connection, and throws for what broke
    // its protocol.
    var lights: AsyncThrowingStream<Set<UInt16>, any Error> { get }
    func close()
}

// Why no input connection opened, when the agent said.
public enum GuestInputOpenFailure: Error, Hashable, Sendable, CustomStringConvertible {
    // An agent without `input/open`, which updates itself to this build.
    case agentTooOld
    // The agent's reason, such as a guest without uinput.
    case refused(String)

    public var description: String {
        switch self {
        case .agentTooOld: "the guest agent has no input/open yet; it takes one when it updates itself"
        case .refused(let reason): "the guest agent refused the input connection: \(reason)"
        }
    }
}
