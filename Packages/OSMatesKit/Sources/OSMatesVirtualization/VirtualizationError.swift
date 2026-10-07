import OSMatesDomain

public enum VirtualizationError: Error, Sendable, Equatable {
    case invalidMACAddress(MACAddress)
    case consoleLogUnavailable(String, String)
    /// The framework rejected the configuration.
    case configurationRejected(String)
    case startFailed(String)
    case stopFailed(String)
}

extension VirtualizationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidMACAddress(let address):
            "\(address) is not accepted as a virtual machine MAC address."
        case .consoleLogUnavailable(let path, let reason):
            "Cannot write the console log to \(path): \(reason)"
        case .configurationRejected(let reason):
            "The Virtualization framework rejected the configuration: \(reason)"
        case .startFailed(let reason):
            "The virtual machine could not start: \(reason)"
        case .stopFailed(let reason):
            "The virtual machine could not stop: \(reason)"
        }
    }
}
