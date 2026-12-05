import Foundation

// Why a machine does not start in macOS Recovery: only a shut-down macOS machine does, and its guest agent doesn't run
// there (ADR-0237).
public enum RecoveryRefusal: Codable, Hashable, Sendable {
    case notMacOS(system: GuestOperatingSystem)
    // Starting, waiting to start, running, paused or stopping.
    case running
    // Its saved memory stays until the person discards it.
    case suspended
    case waitsForAgent
}

extension RecoveryRefusal: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case notMacOS, running, suspended, waitsForAgent
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .notMacOS: .notMacOS
        case .running: .running
        case .suspended: .suspended
        case .waitsForAgent: .waitsForAgent
        }
    }
}
