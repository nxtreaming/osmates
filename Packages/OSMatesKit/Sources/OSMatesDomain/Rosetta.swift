import Foundation

// Rosetta for Linux on its own virtio-fs device, which the Linux guest agent mounts and registers with binfmt_misc
// (ADR-0134).
public enum RosettaShare {
    public static let tag = "rosetta"
}

public enum RosettaAvailability: String, Codable, Hashable, Sendable, CaseIterable {
    case installed
    case notInstalled
    case notSupported

    public var reason: String? {
        switch self {
        case .installed: nil
        case .notInstalled: "Rosetta for Linux isn't installed on this Mac"
        case .notSupported: "this Mac doesn't support Rosetta for Linux"
        }
    }

    public var startNote: String? {
        reason.map { "Started without Rosetta: \($0)." }
    }
}

public enum RosettaGuest: Codable, Hashable, Sendable {
    // `byGuest`: an entry the guest registered itself, for a runtime on the Rosetta share, serves.
    case registered(byGuest: Bool)
    // The guest's words (ADR-0102).
    case failed(reason: String)
}

public struct RosettaStatus: Codable, Hashable, Sendable {
    public var on: Bool
    // The start's answer while the machine runs, the Mac's now otherwise.
    public var availability: RosettaAvailability
    // Nil while the machine does not run.
    public var inThisRun: Bool?
    // Nil before the guest agent answered.
    public var guest: RosettaGuest?
    // While the machine is suspended, whether its saved memory has the share, which its resume keeps; nil otherwise.
    public var saved: Bool?

    public init(
        on: Bool, availability: RosettaAvailability, inThisRun: Bool? = nil, guest: RosettaGuest? = nil,
        saved: Bool? = nil
    ) {
        self.on = on
        self.availability = availability
        self.inThisRun = inThisRun
        self.guest = guest
        self.saved = saved
    }
}

public enum RosettaError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOnThisMachine

    public var description: String {
        switch self {
        case .notOnThisMachine:
            "Rosetta runs x86_64 Linux programs, so only a Linux machine on Virtualization.framework has it."
        }
    }
}

extension RosettaGuest: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case registered, failed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .registered: .registered
        case .failed: .failed
        }
    }
}
