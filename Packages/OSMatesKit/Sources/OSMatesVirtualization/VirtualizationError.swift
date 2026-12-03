import Foundation
import OSMatesDomain

extension Error {
    // The framework's own reason where it gives one, not the general sentence around it.
    var frameworkReason: String {
        (self as NSError).localizedFailureReason ?? localizedDescription
    }
}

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
    case suspendFailed(String)
    case stopFailed(String)
    case pauseFailed(String)
    case displayUnavailable
    case captureFailed(String)
    case inputFailed(String)
    case guestAgentUnreachable(String)
    case macPlatformUnavailable(String)
    case installationFailed(String)
    case sharesUnavailable
    // The framework did not save the memory of a machine that serves these shares.
    case saveRefusedWithShares([String], String)
    case realTimeClockUnavailable
    // Rosetta for Linux was not available when the machine was made, though osmatesd found it at the start.
    case rosettaUnavailable(String)
    // The store did not take Secure Boot on (ADR-0167).
    case secureBootUnavailable(String, String)
    // This Mac's macOS has no Secure Boot calls for the store (ADR-0221).
    case secureBootNeedsMacOS
    case nestedVirtualizationUnsupported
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
        case .secureBootUnavailable(let path, let reason):
            "The firmware's variable store \(path) did not take Secure Boot: \(reason). With Secure Boot off in its "
                + "settings, the machine starts without it."
        case .secureBootNeedsMacOS:
            "\(HostMacOS.unavailable(.linuxSecureBootOnVirtualization)) Turn it off in the machine's settings to start it."
        case .diskUnavailable(let path, let reason):
            "Cannot attach the disk image \(path): \(reason)"
        case .configurationRejected(let reason):
            "Apple Virtualization rejected the configuration: \(reason)"
        case .startFailed(let reason):
            "The virtual machine could not start: \(reason)"
        case .startTimedOut(let limit):
            "The virtual machine did not finish starting within \(limit.formatted(.units(allowed: [.seconds])))."
        case .restoreFailed(let reason):
            "The virtual machine could not be restored from its saved memory: \(reason)"
        case .snapshotFailed(let reason):
            "The snapshot could not be taken: \(reason)"
        case .suspendFailed(let reason):
            "The machine could not be suspended: \(reason)"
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
        case .saveRefusedWithShares(let shares, let reason):
            "The machine's memory was not saved while it serves its shares \(shares.joined(separator: ", ")): "
                + "\(reason.hasSuffix(".") ? String(reason.dropLast()) : reason). Take the shares away in the "
                + "machine's settings, or take a snapshot without memory."
        case .sharesUnavailable:
            "The machine's configuration has no share device tagged \(SharedFolder.tag), which the builder gives "
                + "every machine."
        case .realTimeClockUnavailable:
            "Apple Virtualization keeps the machine's real-time clock, which OSMates does not set."
        case .rosettaUnavailable(let reason):
            "Rosetta for Linux is not available: \(reason)"
        case .nestedVirtualizationUnsupported:
            "This Mac doesn't offer nested virtualization, which needs an M3 chip or later. Turn it off in the "
                + "machine's settings to start the machine."
        }
    }
}
