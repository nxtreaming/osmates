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
    /// The machine has no display, so it has no screen to capture and no keyboard or pointer to use.
    case displayUnavailable(VirtualMachineID)
    case invalidInput(String)
    /// The worker could not capture the screen or deliver input.
    case controlFailed(String)
    case unknownImage(String)
    /// No machine in the library has this name or identifier.
    case noSuchMachine(String)
    case machineExists(String)
    /// The machine is running, so its bundle cannot change.
    case machineRunning(String)
    /// The image could not be downloaded, verified or unpacked.
    case imageUnavailable(String)
    /// The machine's bundle could not be written or removed.
    case storageFailed(String)
    case noSuchSnapshot(String)
    case snapshotFailed(String)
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
        case .displayUnavailable(let id):
            "Virtual machine \(id) has no display."
        case .invalidInput(let reason):
            "The input is invalid: \(reason)"
        case .controlFailed(let reason):
            "The worker could not carry out the request: \(reason)"
        case .unknownImage(let image):
            "There is no image \"\(image)\". See `osmates vm images`."
        case .noSuchMachine(let name):
            "There is no machine named \"\(name)\"."
        case .machineExists(let name):
            "A machine named \"\(name)\" already exists."
        case .machineRunning(let name):
            "\(name) is running. Stop it first."
        case .imageUnavailable(let reason):
            "The image is unavailable: \(reason)"
        case .storageFailed(let reason):
            "The machine's files could not be changed: \(reason)"
        case .noSuchSnapshot(let name):
            "There is no snapshot named \"\(name)\"."
        case .snapshotFailed(let reason):
            "The snapshot could not be taken: \(reason)"
        }
    }
}
