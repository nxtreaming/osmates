import OSMatesDomain
import vmnet

// A vmnet call that failed: with the status it returned, or without an answer (ADR-0078).
public enum VmnetError: Error, Sendable, Equatable {
    public enum Operation: String, Sendable {
        case createConfiguration = "create the network configuration"
        case setSubnet = "set the subnet"
        case setExternalInterface = "set the external interface"
        case addDHCPReservation = "add a DHCP reservation"
        case addPortForward = "add a port forwarding rule"
        case createNetwork = "create the network"
        case serialize = "serialise the network"
        case deserialize = "rebuild the network from its serialisation"
        case startInterface = "start an interface on the network"
        case stopInterface = "stop an interface"
    }

    // The `vmnet_return_t` raw value.
    case refused(Operation, status: UInt32)
    case noAnswer(Operation, after: Duration)
    // An earlier call in the process has not answered for `waited`, so this one was not made.
    case pending(Operation, waited: Duration)

    init(operation: Operation, status: vmnet_return_t) {
        self = .refused(operation, status: status.rawValue)
    }

    public var operation: Operation {
        switch self {
        case .refused(let operation, _), .noAnswer(let operation, _), .pending(let operation, _): operation
        }
    }

    public func problem(at step: HostNetworkProblem.Step) -> HostNetworkProblem {
        switch self {
        case .refused(_, let status):
            HostNetworkProblem(step: step, cause: .refused(status: status, meaning: Self.describe(status)))
        case .noAnswer(_, let limit):
            HostNetworkProblem(step: step, cause: .noAnswer(afterMilliseconds: Self.milliseconds(limit)))
        case .pending(_, let waited):
            HostNetworkProblem(step: step, cause: .pending(waitedMilliseconds: Self.milliseconds(waited)))
        }
    }

    static func milliseconds(_ duration: Duration) -> Int {
        Int(duration / .milliseconds(1))
    }

    static func describe(_ status: UInt32) -> String {
        switch vmnet_return_t(rawValue: status) {
        case .VMNET_FAILURE: "general failure"
        case .VMNET_MEM_FAILURE: "out of memory, or the process lacks the virtualization entitlement"
        case .VMNET_INVALID_ARGUMENT: "invalid argument"
        case .VMNET_SETUP_INCOMPLETE: "setup incomplete"
        case .VMNET_INVALID_ACCESS: "permission denied"
        case .VMNET_PACKET_TOO_BIG: "packet too big"
        case .VMNET_BUFFER_EXHAUSTED: "buffers exhausted"
        case .VMNET_TOO_MANY_PACKETS: "too many packets"
        case .VMNET_SHARING_SERVICE_BUSY: "the network sharing service is busy"
        case .VMNET_NOT_AUTHORIZED: "not authorized"
        default: "unknown status"
        }
    }
}

extension VmnetError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .refused(let operation, let status):
            "Could not \(operation.rawValue): \(Self.describe(status)) (\(status))."
        case .noAnswer(let operation, let limit):
            "Could not \(operation.rawValue): vmnet did not answer within \(HostNetworkProblem.seconds(Self.milliseconds(limit)))."
        case .pending(let operation, let waited):
            "Did not \(operation.rawValue): an earlier vmnet call has not answered for "
                + "\(HostNetworkProblem.seconds(Self.milliseconds(waited)))."
        }
    }
}
