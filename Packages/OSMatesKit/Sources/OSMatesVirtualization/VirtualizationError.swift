import OSMatesDomain

public enum VirtualizationError: Error, Sendable, Equatable {
    case invalidMACAddress(MACAddress)
    case consoleLogUnavailable(String, String)
    case machineIdentifierUnavailable(String, String)
    case variableStoreUnavailable(String, String)
    case diskUnavailable(String, String)
    case configurationRejected(String)
    case startFailed(String)
    // A machine without a network device that did not start within the limit (ADR-0078).
    case startTimedOut(after: Duration)
    case restoreFailed(String)
    case snapshotFailed(String)
    case stopFailed(String)
    case pauseFailed(String)
    case displayUnavailable
    case captureFailed(String)
    case inputFailed(String)
    case guestAgentUnreachable(String)
    case macPlatformUnavailable(String)
    case installationFailed(String)
    case sharesUnavailable
    case realTimeClockUnavailable
}

extension VirtualizationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidMACAddress(let address):
            "\(address) is not accepted as a virtual machine MAC address."
        case .consoleLogUnavailable(let path, let reason):
            "Cannot write the console log to \(path): \(reason)"
        case .machineIdentifierUnavailable(let path, let reason):
            "Cannot read or create the machine identifier at \(path): \(reason)"
        case .variableStoreUnavailable(let path, let reason):
            "Cannot open or create the EFI variable store at \(path): \(reason)"
        case .diskUnavailable(let path, let reason):
            "Cannot attach the disk image \(path): \(reason)"
        case .configurationRejected(let reason):
            "The Virtualization framework rejected the configuration: \(reason)"
        case .startFailed(let reason):
            "The virtual machine could not start: \(reason)"
        case .startTimedOut(let limit):
            "The virtual machine did not finish starting within \(limit.formatted(.units(allowed: [.seconds])))."
        case .restoreFailed(let reason):
            "The virtual machine could not be restored from its saved memory: \(reason)"
        case .snapshotFailed(let reason):
            "The snapshot could not be taken: \(reason)"
        case .stopFailed(let reason):
            "The virtual machine could not stop: \(reason)"
        case .pauseFailed(let reason):
            "The virtual machine could not pause or resume: \(reason)"
        case .displayUnavailable:
            "The virtual machine has no display in a window."
        case .captureFailed(let reason):
            "The display could not be captured: \(reason)"
        case .inputFailed(let reason):
            "The input could not be delivered: \(reason)"
        case .guestAgentUnreachable(let reason):
            "Cannot connect to the guest agent: \(reason)"
        case .macPlatformUnavailable(let reason):
            "The Mac platform cannot be configured: \(reason)"
        case .installationFailed(let reason):
            "macOS could not be installed: \(reason)"
        case .sharesUnavailable:
            SharedFolderError.notOnThisEngine.description
        case .realTimeClockUnavailable:
            "Virtualization.framework keeps the machine's real-time clock, which OSMates does not set."
        }
    }
}
