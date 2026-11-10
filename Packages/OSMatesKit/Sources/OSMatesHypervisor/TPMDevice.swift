import OSMatesDomain
import OSMatesTPM

// Windows keeps the FIFO: its TPM driver copies a CRB's buffer with load and store pairs, whose data aborts carry no
// access to serve (ADR-0105).
enum TPMInterfaceKind: Equatable, Sendable {
    case fifo, commandResponseBuffer

    init(guestSystem: GuestOperatingSystem?) {
        self = guestSystem == .windows ? .fifo : .commandResponseBuffer
    }

    var size: UInt64 {
        switch self {
        case .fifo: MemoryMap.tpmSize
        case .commandResponseBuffer: TPMCommandResponseBuffer.pageSize
        }
    }

    // The TPM2 table's (TCG ACPI Specification 1.3, 8.3).
    var startMethod: UInt32 {
        switch self {
        case .fifo: 6
        case .commandResponseBuffer: 7
        }
    }

    var controlArea: UInt64 {
        switch self {
        case .fifo: 0
        case .commandResponseBuffer: MemoryMap.tpm + TPMCommandResponseBuffer.controlArea
        }
    }

    // A CRB's buffer is its page less the control area, so libtpms must answer within it.
    var bufferSize: Int {
        switch self {
        case .fifo: TPM.defaultBufferSize
        case .commandResponseBuffer: TPMCommandResponseBuffer.bufferSize
        }
    }

    func makeDevice(tpm: any TrustedPlatformModule, interruptLine: @escaping @Sendable (Bool) -> Void = { _ in })
        -> any TPMDevice
    {
        switch self {
        case .fifo: TPMInterface(tpm: tpm, interruptLine: interruptLine)
        case .commandResponseBuffer: TPMCommandResponseBuffer(tpm: tpm, interruptLine: interruptLine)
        }
    }
}

protocol TPMDevice: MMIODevice, Resettable {
    var kind: TPMInterfaceKind { get }
    var isExecuting: Bool { get }
    func restartTPM() throws
    func drain()
    func stop()
}
