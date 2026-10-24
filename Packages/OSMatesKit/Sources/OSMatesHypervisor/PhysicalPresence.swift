import Foundation
import Synchronization

// QEMU's region of docs/specs/tpm.rst, which only TPM0's AML uses; it keeps its bytes across resets (ADR-0051).
final class PhysicalPresence: MMIODevice {
    let base = MemoryMap.tpmPhysicalPresence
    let size = MemoryMap.tpmPhysicalPresenceSize
    private let bytes = Mutex([UInt8](repeating: 0, count: Int(MemoryMap.tpmPhysicalPresenceSize)))

    func read(at offset: UInt64, width: Int) -> UInt64 {
        guard let range = range(at: offset, width: width) else { return 0 }
        return bytes.withLock { bytes in
            range.reversed().reduce(0) { $0 << 8 | UInt64(bytes[$1]) }
        }
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {
        guard let range = range(at: offset, width: width) else { return }
        bytes.withLock { bytes in
            for index in range {
                bytes[index] = UInt8(truncatingIfNeeded: value >> ((index - range.lowerBound) * 8))
            }
        }
    }

    struct SavedState: Codable, Equatable, Sendable {
        var bytes: Data
    }

    func capture() -> DeviceState {
        .physicalPresence(SavedState(bytes: Data(bytes.withLock { $0 })))
    }

    func restore(_ saved: DeviceState) throws {
        guard case .physicalPresence(let saved) = saved else {
            throw DeviceState.mismatch("the TPM's physical presence interface", saved)
        }
        guard saved.bytes.count == Int(size) else {
            throw DeviceState.invalid("the TPM's physical presence interface", "has \(saved.bytes.count) bytes")
        }
        bytes.withLock { $0 = [UInt8](saved.bytes) }
    }

    private func range(at offset: UInt64, width: Int) -> Range<Int>? {
        guard [1, 2, 4, 8].contains(width), offset <= size, UInt64(width) <= size - offset else { return nil }
        return Int(offset)..<Int(offset) + width
    }
}
