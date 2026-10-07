import Foundation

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

    func load<T: FixedWidthInteger>(_ type: T.Type, at address: UInt64) -> T? {
        host(address, count: MemoryLayout<T>.size).map { T(littleEndian: $0.loadUnaligned(as: T.self)) }
    }

    @discardableResult
    func store<T: FixedWidthInteger>(_ value: T, at address: UInt64) -> Bool {
        guard let target = host(address, count: MemoryLayout<T>.size) else { return false }
        target.storeBytes(of: value.littleEndian, as: T.self)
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
