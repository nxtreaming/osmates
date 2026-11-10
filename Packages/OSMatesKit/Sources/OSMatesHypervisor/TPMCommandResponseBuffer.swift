import Foundation
import OSMatesTPM

// A TPM 2.0's Command Response Buffer interface for locality 0 (TCG PC Client Platform TPM Profile 6.5, 6.6); commands
// run off the vCPU threads.
final class TPMCommandResponseBuffer: TPMDevice, @unchecked Sendable {
    static let pageSize: UInt64 = 0x1000
    static let controlArea: UInt64 = 0x40
    static let bufferOffset = 0x80
    static let bufferSize = 0xF80
    let base = MemoryMap.tpm
    let size = TPMCommandResponseBuffer.pageSize
    let kind = TPMInterfaceKind.commandResponseBuffer
    private let tpm: any TrustedPlatformModule
    private let queue = DispatchQueue(label: "com.osmates.tpm")
    // Guards `state`.
    private let lock = NSLock()
    private var state = State()
    private let interruptLine: @Sendable (Bool) -> Void
    private let notice: @Sendable (String) -> Void

    private struct State {
        var granted = false
        var idle = true
        var interrupt = TPMInterrupt(causes: TPMCommandResponseBuffer.interruptCauses)
        // TPM_CRB_CTRL_START, from the guest's write until the response is in the buffer.
        var starting = false
        var cancel: UInt32 = 0
        var buffer = [UInt8](repeating: 0, count: TPMCommandResponseBuffer.bufferSize)
        // Numbers the commands, so that the response of one a reset dropped stays out of the buffer.
        var command = 0
        var executing = 0

        init(command: Int = 0, executing: Int = 0) {
            self.command = command
            self.executing = executing
        }
    }

    private enum Register {
        static let localityState = 0x00
        static let localityControl = 0x08
        static let localityStatus = 0x0C
        static let interfaceIdentifier = 0x30
        static let vendorAndDevice = 0x34
        static let request = 0x40
        static let status = 0x44
        static let cancel = 0x48
        static let start = 0x4C
        static let interruptEnable = 0x50
        static let interruptStatus = 0x54
        static let commandSize = 0x58
        static let commandLow = 0x5C
        static let responseSize = 0x64
        static let responseLow = 0x68
    }

    // A CRB, version 1, of locality 0 alone, with no idle bypass, 64-byte transfers and the selector on CRB, as QEMU's.
    private static let interfaceIdentifier: UInt32 = 1 | 1 << 4 | 3 << 11 | 1 << 14 | 1 << 17
    // Fixed, and writes to them change nothing: the TPM never reads or writes guest RAM.
    private static let bufferAddress = MemoryMap.tpm + UInt64(bufferOffset)

    // TPM_CRB_INT_STS. With locality 0 alone, TPM_LOC_STATE's activeLocality never changes, and locality 0 cannot
    // reset the establishment bit, so those two never happen.
    private enum Interrupts {
        static let start: UInt32 = 1 << 0
        static let commandReady: UInt32 = 1 << 1
        static let establishmentClear: UInt32 = 1 << 2
        static let localityChange: UInt32 = 1 << 3
    }

    static let interruptCauses = [
        TPMInterrupt.Cause(bit: Interrupts.start, name: "response available"),
        TPMInterrupt.Cause(bit: Interrupts.commandReady, name: "command ready"),
        TPMInterrupt.Cause(bit: Interrupts.establishmentClear, name: "establishment clear"),
        TPMInterrupt.Cause(bit: Interrupts.localityChange, name: "locality change"),
    ]
    private static let causeBits = TPMInterrupt(causes: interruptCauses).causeBits
    private static let interruptBits = causeBits | TPMInterrupt.globalEnable

    init(
        tpm: any TrustedPlatformModule, interruptLine: @escaping @Sendable (Bool) -> Void = { _ in },
        notice: @escaping @Sendable (String) -> Void = TPMInterrupt.log
    ) {
        self.tpm = tpm
        self.interruptLine = interruptLine
        self.notice = notice
    }

    // The TPM starts over in `restartTPM`, since a damaged state has to stop the reset.
    func reset() {
        lock.withLock {
            var interrupt = state.interrupt
            interrupt.reset(notice)
            state = State(command: state.command + 1, executing: state.executing)
            state.interrupt = interrupt
            updateLine()
        }
    }

    func restartTPM() throws {
        try tpm.restart()
    }

    var isExecuting: Bool {
        lock.withLock { state.executing > 0 }
    }

    func drain() {
        queue.sync {}
    }

    func stop() {
        lock.withLock { state.interrupt.report(notice) }
        tpm.stop()
    }

    // MARK: - Saved state (ADR-0064, ADR-0105)

    struct SavedState: Codable, Equatable, Sendable {
        var granted: Bool
        var idle: Bool
        var cancel: UInt32
        var interruptEnable: UInt32
        var interruptStatus: UInt32
        var buffer: Data
        var volatileState: Data
    }

    func capture() throws -> DeviceState {
        let crb = lock.withLock { state }
        guard crb.executing == 0, !crb.starting else {
            throw HypervisorError.snapshotFailed("the TPM is still executing a command")
        }
        return .tpmCRB(
            SavedState(
                granted: crb.granted, idle: crb.idle, cancel: crb.cancel, interruptEnable: crb.interrupt.enable,
                interruptStatus: crb.interrupt.status, buffer: Data(crb.buffer), volatileState: try tpm.volatileState())
        )
    }

    // libtpms took the volatile state when the TPM started; this is the CRB's. The machine restores the GIC first, so
    // the line goes to its level again.
    func restore(_ saved: DeviceState) throws {
        guard case .tpmCRB(let saved) = saved else { throw DeviceState.mismatch("the TPM", saved) }
        guard saved.buffer.count == Self.bufferSize, saved.cancel <= 1,
            saved.interruptEnable & ~Self.interruptBits == 0,
            saved.interruptStatus & ~Self.causeBits == 0
        else { throw DeviceState.invalid("the TPM", "has a CRB interface in a state it cannot be in") }
        lock.withLock {
            let line = state.interrupt
            state = State()
            state.interrupt = line
            state.granted = saved.granted
            state.idle = saved.idle
            state.cancel = saved.cancel
            state.interrupt.restore(enable: saved.interruptEnable, status: saved.interruptStatus)
            state.buffer = [UInt8](saved.buffer)
            updateLine()
        }
    }

    // MARK: - Registers

    func read(at offset: UInt64, width: Int) -> UInt64 {
        lock.withLock {
            (0..<width).reduce(0) { value, index in
                value | UInt64(byte(at: Int(offset) + index)) << (index * 8)
            }
        }
    }

    // Each register the access covers takes the bytes that fall in it, the others zero.
    func write(_ value: UInt64, at offset: UInt64, width: Int) {
        let offset = Int(offset)
        lock.withLock {
            defer { updateLine() }
            var register: (offset: Int, value: UInt32, lanes: UInt8)?
            for index in 0..<width {
                let address = offset + index
                let byte = UInt8(truncatingIfNeeded: value >> (index * 8))
                guard address < Self.bufferOffset else {
                    if !state.starting, address < Self.bufferOffset + Self.bufferSize {
                        state.buffer[address - Self.bufferOffset] = byte
                    }
                    continue
                }
                if let current = register, current.offset != address & ~3 {
                    writeRegister(current.value, at: current.offset, lanes: current.lanes)
                    register = nil
                }
                let lane = address & 3
                register = (
                    address & ~3, (register?.value ?? 0) | UInt32(byte) << (lane * 8),
                    (register?.lanes ?? 0) | 1 << lane
                )
            }
            if let register { writeRegister(register.value, at: register.offset, lanes: register.lanes) }
        }
    }

    private func byte(at offset: Int) -> UInt8 {
        guard offset < Self.bufferOffset else {
            return offset < Self.bufferOffset + Self.bufferSize ? state.buffer[offset - Self.bufferOffset] : 0
        }
        return UInt8(truncatingIfNeeded: register(at: offset & ~3) >> ((offset & 3) * 8))
    }

    private func register(at offset: Int) -> UInt32 {
        switch offset {
        case Register.localityState:
            // tpmRegValidSts, the establishment bit as the FIFO has it, and locAssigned.
            1 << 7 | 1 | (state.granted ? 1 << 1 : 0)
        case Register.localityStatus: state.granted ? 1 : 0
        case Register.interfaceIdentifier: Self.interfaceIdentifier
        case Register.vendorAndDevice: DeviceIdentifiers.tpmDeviceAndVendor
        case Register.status: state.idle ? 1 << 1 : 0
        case Register.cancel: state.cancel
        case Register.start: state.starting ? 1 : 0
        case Register.interruptEnable: state.interrupt.enable
        case Register.interruptStatus: state.interrupt.status
        case Register.commandSize, Register.responseSize: UInt32(Self.bufferSize)
        case Register.commandLow, Register.responseLow: UInt32(truncatingIfNeeded: Self.bufferAddress)
        default: 0
        }
    }

    // REQ is taken without the locality, and Start from Idle, as QEMU's CRB does; the interrupt's registers only from
    // the granted locality (PTP 7.2). cmdReady is done at once.
    private func writeRegister(_ value: UInt32, at offset: Int, lanes: UInt8) {
        switch offset {
        case Register.localityControl:
            if value == 1 { state.granted = true } else if value == 2 { state.granted = false }
        case Register.request:
            if value == 1 {
                state.idle = false
                state.interrupt.raise(Interrupts.commandReady)
            } else if value == 2 {
                state.idle = true
            }
        case Register.interruptEnable, Register.interruptStatus:
            guard state.granted else {
                state.interrupt.ignoreWrite("while locality 0 is not granted", notice: notice)
                break
            }
            if offset == Register.interruptStatus {
                state.interrupt.acknowledge(value)
                break
            }
            let mask = (0..<4).reduce(UInt32(0)) { lanes & 1 << $1 != 0 ? $0 | 0xFF << ($1 * 8) : $0 }
            state.interrupt.enable = (state.interrupt.enable & ~mask | value & mask) & Self.interruptBits
        case Register.cancel where lanes & 1 != 0:
            let cancel = value & 1
            if cancel == 1, state.cancel == 0, state.starting { tpm.cancel() }
            state.cancel = cancel
        case Register.start where value & 1 != 0 && state.granted && !state.starting:
            execute()
        default:
            break
        }
    }

    // MARK: - Execution

    private func execute() {
        let size = state.buffer[2..<6].reduce(0) { $0 << 8 | Int($1) }
        let command = Data(state.buffer[0..<min(max(size, 10), Self.bufferSize)])
        state.starting = true
        state.command += 1
        state.executing += 1
        let number = state.command
        queue.async { [self] in
            var response = tpm.execute(command, locality: 0)
            // So that a response's header never claims more than the buffer holds.
            if response.count > Self.bufferSize { response = TPM.failureResponse }
            lock.withLock {
                state.executing -= 1
                guard state.command == number, state.starting else { return }
                state.buffer = [UInt8](response) + [UInt8](repeating: 0, count: Self.bufferSize - response.count)
                state.starting = false
                state.interrupt.raise(Interrupts.start)
                updateLine()
            }
        }
    }

    private func updateLine() {
        state.interrupt.drive(interruptLine, notice: notice)
    }
}
