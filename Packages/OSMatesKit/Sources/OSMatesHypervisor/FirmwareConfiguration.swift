import Foundation
import Synchronization

// QEMU's fw_cfg, MMIO with DMA (docs/specs/fw_cfg.rst), which EDK2 reads named files from.
final class FirmwareConfiguration: MMIODevice, Resettable {
    let base: UInt64
    let size: UInt64 = 0x18
    private let memory: GuestMemory
    private let state: Mutex<State>
    // Files go back to what the host gave, without what the guest wrote to them.
    private let initial: State

    struct File {
        var name: String
        var data: Data
        // Called with the file's contents after the guest writes to it; files without one are read-only.
        var written: (@Sendable (Data) -> Void)?
    }

    private struct State {
        var items: [UInt16: Data]
        var files: [UInt16: File]
        var selector: UInt16 = 0
        var offset = 0
        var dmaHigh: UInt64 = 0
    }

    private static let firstFile: UInt16 = 0x20

    init(base: UInt64, memory: GuestMemory, items: [UInt16: Data] = [:], files: [File]) {
        self.base = base
        self.memory = memory
        var directory = Data()
        directory.append(contentsOf: UInt32(files.count).bigEndianBytes)
        var numbered: [UInt16: File] = [:]
        for (index, file) in files.enumerated() {
            let selector = Self.firstFile + UInt16(index)
            numbered[selector] = file
            directory.append(contentsOf: UInt32(file.data.count).bigEndianBytes)
            directory.append(contentsOf: withUnsafeBytes(of: selector.bigEndian, Array.init))
            directory.append(contentsOf: [0, 0])
            var name = Array(file.name.utf8.prefix(55))
            name += [UInt8](repeating: 0, count: 56 - name.count)
            directory.append(contentsOf: name)
        }
        let fixed: [UInt16: Data] = [
            0x0000: Data("QEMU".utf8),
            // The traditional interface and DMA.
            0x0001: Data([0x03, 0, 0, 0]),
            0x0019: directory,
        ]
        initial = State(items: items.merging(fixed) { _, fixed in fixed }, files: numbered)
        state = Mutex(initial)
    }

    func reset() {
        state.withLock { $0 = initial }
    }

    struct SavedState: Codable, Equatable, Sendable {
        var selector: UInt16
        var offset: Int
        var dmaHigh: UInt64
        var written: [String: Data]
    }

    func capture() -> DeviceState {
        state.withLock { state in
            var written: [String: Data] = [:]
            for (selector, file) in state.files where file.written != nil && file.data != initial.files[selector]?.data
            {
                written[file.name] = file.data
            }
            return .firmwareConfiguration(
                SavedState(selector: state.selector, offset: state.offset, dmaHigh: state.dmaHigh, written: written))
        }
    }

    // A written file gets its contents back without its callback: what the guest's write did is in the saved state
    // of the device it went to.
    func restore(_ saved: DeviceState) throws {
        guard case .firmwareConfiguration(let saved) = saved else { throw DeviceState.mismatch("fw_cfg", saved) }
        guard saved.dmaHigh <= UInt32.max else { throw DeviceState.invalid("fw_cfg", "has a DMA address out of range") }
        try state.withLock { state in
            var restored = initial
            for (name, data) in saved.written {
                guard let selector = restored.files.first(where: { $0.value.name == name })?.key,
                    let file = restored.files[selector], file.written != nil, file.data.count == data.count
                else { throw DeviceState.invalid("fw_cfg", "has no writable file \(name) of \(data.count) bytes") }
                restored.files[selector]?.data = data
            }
            guard (0...Self.contents(of: saved.selector, in: restored).count).contains(saved.offset) else {
                throw DeviceState.invalid("fw_cfg", "has an offset past the end of its item")
            }
            restored.selector = saved.selector
            restored.offset = saved.offset
            restored.dmaHigh = saved.dmaHigh
            state = restored
        }
    }

    func read(at offset: UInt64, width: Int) -> UInt64 {
        guard offset == 0 else { return 0 }
        return state.withLock { state in
            let item = Self.contents(of: state.selector, in: state)
            var value: UInt64 = 0
            // Bytes come in order, whatever the width of the read.
            let count = min(width, max(0, item.count - state.offset))
            for index in 0..<count {
                value |= UInt64(item[item.startIndex + state.offset + index]) << (8 * index)
            }
            state.offset += count
            return value
        }
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {
        switch (offset, width) {
        case (0x08, 2):
            state.withLock { state in
                state.selector = UInt16(truncatingIfNeeded: value).byteSwapped
                state.offset = 0
            }
        case (0x10, 8):
            transfer(at: value.byteSwapped)
        case (0x10, 4):
            state.withLock { $0.dmaHigh = UInt64(UInt32(truncatingIfNeeded: value).byteSwapped) }
        case (0x14, 4):
            transfer(at: state.withLock { $0.dmaHigh } << 32 | UInt64(UInt32(truncatingIfNeeded: value).byteSwapped))
        default:
            break
        }
    }

    private static func contents(of selector: UInt16, in state: State) -> Data {
        state.items[selector] ?? state.files[selector]?.data ?? Data()
    }

    // A DMA request: control, length and address, big-endian, which the device clears when it has finished. As QEMU's
    // As QEMU's fw_cfg_dma_transfer does.
    private func transfer(at address: UInt64) {
        guard let request = memory.read(address, count: 16) else { return }
        let control = UInt32(bigEndianBytes: request.prefix(4))
        let length = Int(UInt32(bigEndianBytes: request.dropFirst(4).prefix(4)))
        let target =
            UInt64(UInt32(bigEndianBytes: request.dropFirst(8).prefix(4))) << 32
            | UInt64(UInt32(bigEndianBytes: request.dropFirst(12).prefix(4)))
        var failed = false
        var written: (@Sendable (Data) -> Void, Data)?
        state.withLock { state in
            if control & 0x08 != 0 {
                state.selector = UInt16(truncatingIfNeeded: control >> 16)
                state.offset = 0
            }
            guard length > 0, control & (0x02 | 0x04 | 0x10) != 0 else { return }
            let item = Self.contents(of: state.selector, in: state)
            let available = min(length, max(0, item.count - state.offset))
            if control & 0x02 != 0 {
                if let destination = memory.host(target, count: length) {
                    item.withUnsafeBytes { bytes in
                        guard available > 0, let source = bytes.baseAddress else { return }
                        destination.copyMemory(from: source + state.offset, byteCount: available)
                    }
                    destination.advanced(by: available).initializeMemory(
                        as: UInt8.self, repeating: 0, count: length - available)
                } else {
                    failed = true
                }
            } else if control & 0x10 != 0 {
                if var file = state.files[state.selector], let callback = file.written, available == length,
                    let data = memory.read(target, count: length)
                {
                    file.data.replaceSubrange(state.offset..<state.offset + length, with: data)
                    state.files[state.selector] = file
                    written = (callback, file.data)
                } else {
                    failed = true
                }
            }
            state.offset += available
        }
        if let (callback, data) = written {
            callback(data)
        }
        memory.write(Data(UInt32(failed ? 1 : 0).bigEndianBytes), at: address)
    }
}

extension UInt32 {
    init(bigEndianBytes bytes: Data) {
        self = bytes.reduce(0) { $0 << 8 | UInt32($1) }
    }
}
