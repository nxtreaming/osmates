import Foundation

// A machine that runs its own hypervisor: EL2 on OSMates' engine, Virtualization.framework's nested mode for Linux.
// Apple offers it from the M3 chip on and never for macOS guests (ADR-0205).
public enum NestedVirtualizationError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOnMacOS
    case notOnThisMac

    public var description: String {
        switch self {
        case .notOnMacOS:
            "Apple offers no nested virtualization for macOS machines."
        case .notOnThisMac:
            "This Mac doesn't offer nested virtualization, which needs an M3 chip or later."
        }
    }
}

extension VirtualMachineEngineKind {
    public func takesNestedVirtualization(_ system: GuestOperatingSystem?) -> Bool {
        has(.nestedVirtualization, for: system)
    }
}
