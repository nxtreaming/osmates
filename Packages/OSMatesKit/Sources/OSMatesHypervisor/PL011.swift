import Foundation
import Synchronization

// The ARM PL011 UART (ARM DDI 0183): the serial console. Output goes to `output`; input waits in a queue.
final class PL011: MMIODevice, Resettable {
    let base: UInt64
    let size = MemoryMap.deviceSize
    // On the vCPU thread that stored the byte: it goes to the console log, which never waits for the file (ADR-0073).
    private let output: @Sendable (UInt8) -> Void
    private let state = Mutex<(input: [UInt8], registers: [UInt64: UInt64])>(([], [:]))

    init(base: UInt64, output: @escaping @Sendable (UInt8) -> Void) {
        self.base = base
        self.output = output
    }

    func reset() {
        state.withLock { $0 = ([], [:]) }
    }

    struct SavedState: Codable, Equatable, Sendable {
        var input: [UInt8]
        var registers: [UInt64: UInt64]
    }

    func capture() -> DeviceState {
        state.withLock { .uart(SavedState(input: $0.input, registers: $0.registers)) }
    }

    func restore(_ saved: DeviceState) throws {
        guard case .uart(let saved) = saved else { throw DeviceState.mismatch("the UART", saved) }
        guard saved.registers.keys.allSatisfy({ $0 < size }), saved.input.count <= Self.inputLimit else {
            throw DeviceState.invalid("the UART", "has registers outside its block or too much input")
        }
        state.withLock { $0 = (saved.input, saved.registers) }
    }

    // Input the host sends the console waits here; nothing sends megabytes of it.
    private static let inputLimit = 1 << 20

    func receive(_ bytes: [UInt8]) {
        state.withLock { $0.input.append(contentsOf: bytes) }
    }

    func read(at offset: UInt64, width: Int) -> UInt64 {
        if let identification = PrimeCell.identification(at: offset, peripheral: [0x11, 0x10, 0x14, 0x00]) {
            return identification
        }
        return state.withLock { state in
            let hasInput = !state.input.isEmpty
            switch offset {
            case Register.data:
                return hasInput ? UInt64(state.input.removeFirst()) : 0
            case Register.flags:
                // The transmit FIFO is always empty: the console log takes output at once.
                return Flag.transmitEmpty | (hasInput ? 0 : Flag.receiveEmpty)
            case Register.rawInterrupts:
                return Interrupt.transmit | (hasInput ? Interrupt.receive : 0)
            case Register.maskedInterrupts:
                let raw = Interrupt.transmit | (hasInput ? Interrupt.receive : 0)
                return raw & (state.registers[Register.interruptMask] ?? 0)
            default:
                return state.registers[offset] ?? 0
            }
        }
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {
        if offset == Register.data {
            output(UInt8(truncatingIfNeeded: value))
            return
        }
        state.withLock { $0.registers[offset] = value }
    }

    private enum Register {
        static let data: UInt64 = 0x000
        static let flags: UInt64 = 0x018
        static let interruptMask: UInt64 = 0x038
        static let rawInterrupts: UInt64 = 0x03C
        static let maskedInterrupts: UInt64 = 0x040
    }

    private enum Flag {
        static let receiveEmpty: UInt64 = 1 << 4
        static let transmitEmpty: UInt64 = 1 << 7
    }

    private enum Interrupt {
        static let receive: UInt64 = 1 << 4
        static let transmit: UInt64 = 1 << 5
    }
}
