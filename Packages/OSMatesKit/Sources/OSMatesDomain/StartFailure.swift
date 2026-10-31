import Foundation

// Why a worker's start failed, as osmatesd words it (ADR-0104).
public enum StartFailure: Codable, Hashable, Sendable {
    case network(HostNetworkProblem)
    // Virtualization.framework refused the start past its limit of macOS machines, after its retries.
    case machineLimit
    case noRoom(volume: String, available: UInt64?)
    case restoreImage(RestoreImageProblem)
    // VZMacHardwareModel.isSupported is false for the bundle's model (ADR-0132).
    case hardwareModelUnsupported
}

// An engine throws it, which the worker reports and osmatesd words.
extension StartFailure: Error, CustomStringConvertible {
    public var description: String {
        switch self {
        case .network(let problem): problem.description
        case .machineLimit:
            "Virtualization.framework runs at most two macOS machines at once, and refused this one."
        case .noRoom(let volume, _): "\(volume) ran out of space."
        case .restoreImage(let problem): problem.description
        case .hardwareModelUnsupported: "This Mac doesn't run the machine's Mac hardware model."
        }
    }
}
