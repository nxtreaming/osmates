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
    // The disc of a machine whose disk has no boot loader did not open or could not be cloned (ADR-0204).
    case nothingToStartFrom(disc: String, reason: DiscRefusal)
}

// An engine or the worker's runner throws it, which the worker reports and osmatesd words.
extension StartFailure: Error, CustomStringConvertible {
    public var description: String {
        switch self {
        case .network(let problem): problem.description
        case .machineLimit:
            "Apple Virtualization runs at most two macOS machines at once, and refused this one."
        case .noRoom(let volume, _): "\(volume) ran out of space."
        case .restoreImage(let problem): problem.description
        case .hardwareModelUnsupported: "This Mac doesn't run the machine's Mac hardware model."
        case .nothingToStartFrom(let disc, let reason):
            "Its disk has no boot loader, and the disc in its drive did not open. \(reason.sentence(name: disc))"
        }
    }
}
