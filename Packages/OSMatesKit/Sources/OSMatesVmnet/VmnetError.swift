import vmnet

/// A vmnet call that failed, with the status it returned.
public struct VmnetError: Error, Sendable {
    public enum Operation: String, Sendable {
        case createConfiguration = "create the network configuration"
        case setSubnet = "set the subnet"
        case addDHCPReservation = "add a DHCP reservation"
        case addPortForward = "add a port forwarding rule"
        case createNetwork = "create the network"
        case serialize = "serialise the network"
        case deserialize = "rebuild the network from its serialisation"
        case startInterface = "start an interface on the network"
    }

    public var operation: Operation
    /// The `vmnet_return_t` raw value.
    public var status: UInt32

    public init(operation: Operation, status: vmnet_return_t) {
        self.operation = operation
        self.status = status.rawValue
    }
}

extension VmnetError: CustomStringConvertible {
    public var description: String {
        "Could not \(operation.rawValue): \(Self.describe(status)) (\(status))."
    }

    private static func describe(_ status: UInt32) -> String {
        switch vmnet_return_t(rawValue: status) {
        case .VMNET_FAILURE: "general failure"
        case .VMNET_MEM_FAILURE: "out of memory, or the process lacks the virtualization entitlement"
        case .VMNET_INVALID_ARGUMENT: "invalid argument"
        case .VMNET_SETUP_INCOMPLETE: "setup incomplete"
        case .VMNET_INVALID_ACCESS: "permission denied"
        case .VMNET_SHARING_SERVICE_BUSY: "the network sharing service is busy"
        case .VMNET_NOT_AUTHORIZED: "not authorized"
        default: "unknown status"
        }
    }
}
