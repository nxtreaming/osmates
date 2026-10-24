import Darwin
import Foundation
import Hypervisor
import Synchronization

// CFI flash with Intel's command set, as two 16-bit chips side by side like QEMU's virt machine, which EDK2's
// variable store driver writes to. In read-array mode the guest reads the backing memory directly; every write traps.
final class Flash: MMIODevice, Resettable, @unchecked Sendable {
    // `memory` is only written under `state`'s lock.
    let base: UInt64
    let size: UInt64
    private let memory: UnsafeMutableRawPointer
    private let writable: Bool
    private let state = Mutex(Mode.readArray)
    static let blockSize: UInt64 = 256 * 1024

    enum Mode: Codable, Equatable, Sendable {
        case readArray
        case status
        case identifier
        case eraseSetup
        case programSetup
        case bufferCount
        case buffer(left: Int)
        case bufferConfirm
        case lockSetup
    }

    init(base: UInt64, memory: UnsafeMutableRawPointer, size: UInt64, writable: Bool) {
        self.base = base
        self.memory = memory
        self.size = size
        self.writable = writable
    }

    // Back in read-array mode, as after power-on.
    func reset() {
        state.withLock { mode in
            guard mode != .readArray else { return }
            mode = .readArray
            try? mapForReading()
        }
    }

    // The variable store's writes in its file, before a snapshot copies it (ADR-0064).
    func synchronize() throws {
        guard writable else { return }
        try state.withLock { _ in
            guard msync(memory, Int(size), MS_SYNC) == 0 else {
                throw HypervisorError.snapshotFailed(
                    "cannot write the variable store: \(String(cString: strerror(errno)))")
            }
        }
    }

    // The contents are the file's.
    struct SavedState: Codable, Equatable, Sendable {
        var mode: Mode
    }

    func capture() -> DeviceState {
        .flash(SavedState(mode: state.withLock { $0 }))
    }

    // Into banks mapped for reading, as a new machine has them.
    func restore(_ saved: DeviceState) throws {
        guard case .flash(let saved) = saved else { throw DeviceState.mismatch("a flash bank", saved) }
        if case .buffer(let left) = saved.mode, !(1...0x1_0000).contains(left) {
            throw DeviceState.invalid("a flash bank", "has a write buffer of \(left) words")
        }
        guard writable || saved.mode == .readArray else {
            throw DeviceState.invalid("the firmware's flash", "takes no commands")
        }
        state.withLock { mode in
            mode = saved.mode
            if mode != .readArray { hv_vm_unmap(base, Int(size)) }
        }
    }

    func mapForReading() throws {
        try check(hv_vm_map(memory, base, Int(size), hv_memory_flags_t(HV_MEMORY_READ | HV_MEMORY_EXEC)), "hv_vm_map")
    }

    func read(at offset: UInt64, width: Int) -> UInt64 {
        state.withLock { mode in
            switch mode {
            case .readArray: return value(at: offset, width: width)
            case .identifier: return 0
            default: return Self.ready
            }
        }
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {
        guard writable else { return }
        state.withLock { mode in
            let command = UInt8(truncatingIfNeeded: value)
            let previous = mode
            switch mode {
            case .eraseSetup:
                if command == 0xD0 {
                    let start = offset - offset % Self.blockSize
                    memory.advanced(by: Int(start)).initializeMemory(
                        as: UInt8.self, repeating: 0xFF, count: Int(Self.blockSize))
                }
                mode = .status
            case .programSetup:
                store(value, at: offset, width: width)
                mode = .status
            case .bufferCount:
                // The number of 32-bit words to follow, less one.
                mode = .buffer(left: Int(value & 0xFFFF) + 1)
            case .buffer(let left):
                store(value, at: offset, width: width)
                mode = left > 1 ? .buffer(left: left - 1) : .bufferConfirm
            case .bufferConfirm, .lockSetup:
                mode = .status
            default:
                switch command {
                case 0xFF, 0xF0: mode = .readArray
                case 0x70, 0x50: mode = .status
                case 0x90, 0x98: mode = .identifier
                case 0x20: mode = .eraseSetup
                case 0x40, 0x10: mode = .programSetup
                case 0xE8: mode = .bufferCount
                case 0x60: mode = .lockSetup
                default: break
                }
            }
            // Reads trap while the chips answer commands, and go to memory again in read-array mode.
            if previous == .readArray, mode != .readArray {
                hv_vm_unmap(base, Int(size))
            } else if previous != .readArray, mode == .readArray {
                try? mapForReading()
            }
        }
    }

    // Both chips report ready.
    private static let ready: UInt64 = 0x0080_0080

    private func value(at offset: UInt64, width: Int) -> UInt64 {
        guard offset + UInt64(width) <= size else { return 0 }
        var result: UInt64 = 0
        withUnsafeMutableBytes(of: &result) { bytes in
            bytes.copyMemory(from: UnsafeRawBufferPointer(start: memory.advanced(by: Int(offset)), count: width))
        }
        return result
    }

    private func store(_ value: UInt64, at offset: UInt64, width: Int) {
        guard offset + UInt64(width) <= size else { return }
        withUnsafeBytes(of: value) { bytes in
            UnsafeMutableRawBufferPointer(start: memory.advanced(by: Int(offset)), count: width)
                .copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes.prefix(width)))
        }
    }
}
