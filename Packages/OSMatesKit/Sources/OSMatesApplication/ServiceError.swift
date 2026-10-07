import OSMatesDomain

/// Why the service refused or failed a request. It is `Codable` because it crosses process boundaries.
public enum ServiceError: Error, Codable, Hashable, Sendable {
    case invalidSpecification(String)
    case alreadyRunning(VirtualMachineID)
    case unknownMachine(VirtualMachineID)
    /// The machine's worker has not checked in yet, so it cannot be reached.
    case workerNotReady(VirtualMachineID)
    case networkUnavailable(String)
    case launchFailed(String)
}

extension ServiceError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidSpecification(let reason):
            "The virtual machine specification is invalid: \(reason)"
        case .alreadyRunning(let id):
            "Virtual machine \(id) is already running."
        case .unknownMachine(let id):
            "There is no virtual machine \(id)."
        case .workerNotReady(let id):
            "Virtual machine \(id) is still starting; try again in a moment."
        case .networkUnavailable(let reason):
            "The network is unavailable: \(reason)"
        case .launchFailed(let reason):
            "The worker could not be launched: \(reason)"
        }
    }
}
