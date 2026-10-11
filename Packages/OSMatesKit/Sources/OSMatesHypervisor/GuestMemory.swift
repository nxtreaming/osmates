import Foundation
import Synchronization

// The guest's RAM as the host sees it, for devices that read and write it by DMA.
struct GuestMemory: @unchecked Sendable {
    // Only the guest's own accesses and the devices it programs touch this memory, as on real hardware.
    let base: UInt64
    let size: UInt64
    let pointer: UnsafeMutableRawPointer

    // The host address of `count` bytes at guest address `address`, or nil outside RAM.
    func host(_ address: UInt64, count: Int) -> UnsafeMutableRawPointer? {
        guard address >= base, count >= 0, address - base <= size, UInt64(count) <= size - (address - base) else {
            return nil
        }
        return pointer.advanced(by: Int(address - base))
    }

    func read(_ address: UInt64, count: Int) -> Data? {
        host(address, count: count).map { Data(bytes: $0, count: count) }
    }

    // One access when aligned, as the guest's are: a ring's indexes change while the other side reads them.
    func load<T: FixedWidthInteger>(_ type: T.Type, at address: UInt64) -> T? {
        guard let source = host(address, count: MemoryLayout<T>.size) else { return nil }
        let value: T
        switch (MemoryLayout<T>.size, Int(bitPattern: source) % MemoryLayout<T>.size) {
        case (2, 0): value = T(truncatingIfNeeded: source.atomic(UInt16.self).pointee.load(ordering: .relaxed))
        case (4, 0): value = T(truncatingIfNeeded: source.atomic(UInt32.self).pointee.load(ordering: .relaxed))
        case (8, 0): value = T(truncatingIfNeeded: source.atomic(UInt64.self).pointee.load(ordering: .relaxed))
        default: value = source.loadUnaligned(as: T.self)
        }
        return T(littleEndian: value)
    }

    @discardableResult
    func store<T: FixedWidthInteger>(_ value: T, at address: UInt64) -> Bool {
        guard let target = host(address, count: MemoryLayout<T>.size) else { return false }
        let value = value.littleEndian
        switch (MemoryLayout<T>.size, Int(bitPattern: target) % MemoryLayout<T>.size) {
        case (2, 0): target.atomic(UInt16.self).pointee.store(UInt16(truncatingIfNeeded: value), ordering: .relaxed)
        case (4, 0): target.atomic(UInt32.self).pointee.store(UInt32(truncatingIfNeeded: value), ordering: .relaxed)
        case (8, 0): target.atomic(UInt64.self).pointee.store(UInt64(truncatingIfNeeded: value), ordering: .relaxed)
        default: target.storeBytes(of: value, as: T.self)
        }
        return true
    }

    @discardableResult
    func write(_ data: Data, at address: UInt64) -> Bool {
        guard let target = host(address, count: data.count) else { return false }
        data.withUnsafeBytes {
            target.copyMemory(from: $0.baseAddress ?? UnsafeRawPointer(target), byteCount: data.count)
        }
        return true
    }
}

extension UnsafeMutableRawPointer {
    fileprivate func atomic<Word: AtomicRepresentable>(_ type: Word.Type) -> UnsafeMutablePointer<Atomic<Word>> {
        bindMemory(to: Atomic<Word>.self, capacity: 1)
    }
}
