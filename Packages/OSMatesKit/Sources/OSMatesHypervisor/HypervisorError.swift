import Hypervisor

public enum HypervisorError: Error, Equatable, Sendable {
    case call(String, Int32)
    case firmwareUnavailable(String, String)
    case diskUnavailable(String, String)
    case unhandledException(syndrome: UInt64, address: UInt64)
    case unsupported(String)
    case guestAgentUnreachable(String)
    case snapshotFailed(String)
    case savedStateUnusable(String)
    case cpuStopped(Int)
    // More than this Mac's engine gives a machine, with the limit (ADR-0079).
    case overLimit(String)
    // This Mac's GIC redistributor region and the room the memory map has for it, in bytes (ADR-0018).
    case redistributorRegionTooLarge(size: UInt64, room: UInt64)
    // The machine has nested virtualization, and this Mac's Hypervisor.framework gives no EL2 (ADR-0205).
    case nestedVirtualizationUnsupported
}

extension HypervisorError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .call(let function, let result):
            "Hypervisor.framework refused \(function) (\(String(UInt32(bitPattern: result), radix: 16)))."
        case .firmwareUnavailable(let path, let reason):
            "The firmware at \(path) cannot be used: \(reason)"
        case .diskUnavailable(let path, let reason):
            "The disk image at \(path) cannot be used: \(reason)"
        case .unhandledException(let syndrome, let address):
            "The guest raised an exception OSMates does not handle (syndrome \(String(syndrome, radix: 16)), "
                + "address \(String(address, radix: 16)))."
        case .unsupported(let what):
            "The Hypervisor engine does not support \(what) yet."
        case .guestAgentUnreachable(let reason):
            "The guest agent cannot be reached: \(reason)."
        case .snapshotFailed(let reason):
            "The snapshot failed: \(reason)"
        case .overLimit(let what):
            "The machine asks for \(what)."
        case .savedStateUnusable(let reason):
            "The saved state cannot be restored: \(reason)"
        case .cpuStopped(let index):
            "vCPU \(index) stopped before it could save or restore its state."
        case .redistributorRegionTooLarge(let size, let room):
            "This Mac's Hypervisor.framework gives the GIC a redistributor region of \(binarySize(size)), and the "
                + "engine's memory map has room for \(binarySize(room)), so the engine runs no machine."
        case .nestedVirtualizationUnsupported:
            "This Mac doesn't offer nested virtualization, which needs an M3 chip or later. Turn it off in the "
                + "machine's settings to start the machine."
        }
    }
}

func binarySize(_ bytes: UInt64) -> String {
    bytes % (1 << 20) == 0 ? "\(bytes >> 20) MiB" : "\(bytes >> 10) KiB"
}

func check(_ result: hv_return_t, _ function: String) throws {
    guard result == HV_SUCCESS else { throw HypervisorError.call(function, result) }
}
