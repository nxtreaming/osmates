import Foundation
import Synchronization

// A split virtqueue (VIRTIO 1.3, 2.7, whose section numbers these are), from the device's side. Its owner serializes
// the calls.
struct Virtqueue {
    let maximumSize: UInt16

    // What the driver set up through the common configuration (4.1.4.3).
    var size: UInt16
    var vector: UInt16 = VirtioPCIFunction.noVector
    var enabled = false
    var descriptors: UInt64 = 0
    var driverArea: UInt64 = 0
    var deviceArea: UInt64 = 0
    // VIRTIO_F_INDIRECT_DESC and VIRTIO_F_EVENT_IDX, when the driver took them.
    var allowsIndirect = false
    var usesEventIndex = false
    // The next entry of the available ring the device takes, and of the used ring it fills.
    private var nextAvailable: UInt16 = 0
    private var nextUsed: UInt16 = 0
    // The used ring's index when the device last decided whether to notify the driver.
    private var notifiedUsed: UInt16 = 0

    init(maximumSize: UInt16) {
        self.maximumSize = maximumSize
        size = maximumSize
    }

    // A request: the buffers the driver wrote and those it left for the device, in order, as guest addresses.
    struct Chain {
        var head: UInt16
        var readable: [(address: UInt64, length: Int)] = []
        var writable: [(address: UInt64, length: Int)] = []

        var readableLength: Int { readable.reduce(0) { $0 + $1.length } }
        var writableLength: Int { writable.reduce(0) { $0 + $1.length } }
    }

    enum Failure: Error, Equatable {
        // A ring or a chain the driver described wrongly (2.7.5.2, 2.7.5.3.1): more chains outstanding than the
        // queue's size, a loop, a chain longer than the queue, a buffer outside memory, a readable buffer after a
        // writable one, or an indirect table that is not one.
        case malformed
    }

    private static let next: UInt16 = 1
    private static let write: UInt16 = 2
    private static let indirect: UInt16 = 4
    private static let noInterrupt: UInt16 = 1

    // used_event, after the available ring, and avail_event, after the used ring (2.7.6, 2.7.8).
    private var usedEvent: UInt64 { driverArea + 4 + UInt64(size) * 2 }
    private var availableEvent: UInt64 { deviceArea + 4 + UInt64(size) * 8 }

    // Whether the descriptor table, the driver area and the device area, with their event fields, are in memory
    // (2.7). Every address the queue computes from them then is too.
    func isInside(_ memory: GuestMemory) -> Bool {
        let size = Int(size)
        return memory.host(descriptors, count: 16 * size) != nil && memory.host(driverArea, count: 6 + 2 * size) != nil
            && memory.host(deviceArea, count: 6 + 8 * size) != nil
    }

    // The chains the driver made available since the last call (2.7.13). With VIRTIO_F_EVENT_IDX it then asks for a
    // notification of the next one, and looks again: one made available before the driver saw that request would
    // otherwise wait for a notification that never comes (2.7.10).
    mutating func takeAvailable(from memory: GuestMemory) throws(Failure) -> [Chain] {
        guard enabled else { return [] }
        var chains: [Chain] = []
        while true {
            guard let index = memory.load(UInt16.self, at: driverArea + 2) else { throw .malformed }
            if index == nextAvailable {
                guard usesEventIndex, memory.store(nextAvailable, at: availableEvent) else { return chains }
                atomicMemoryFence(ordering: .sequentiallyConsistent)
                guard memory.load(UInt16.self, at: driverArea + 2) != nextAvailable else { return chains }
                continue
            }
            // The driver never has more than the ring's size made available and not yet used: each such chain holds a
            // descriptor of the table.
            guard index &- nextAvailable <= size, index &- nextUsed <= size else { throw .malformed }
            // The ring's entries are read after its index, as the driver wrote them before it.
            atomicMemoryFence(ordering: .acquiring)
            while nextAvailable != index {
                let slot = driverArea + 4 + UInt64(nextAvailable % size) * 2
                guard let head = memory.load(UInt16.self, at: slot) else { throw .malformed }
                chains.append(try chain(from: head, in: memory))
                nextAvailable &+= 1
            }
        }
    }

    // MARK: - Saved state (ADR-0064)

    struct SavedState: Codable, Equatable, Sendable {
        var size: UInt16
        var vector: UInt16
        var enabled: Bool
        var descriptors: UInt64
        var driverArea: UInt64
        var deviceArea: UInt64
        var allowsIndirect: Bool
        var usesEventIndex: Bool
        var nextAvailable: UInt16
        var nextUsed: UInt16
        var notifiedUsed: UInt16
    }

    var saved: SavedState {
        SavedState(
            size: size, vector: vector, enabled: enabled, descriptors: descriptors, driverArea: driverArea,
            deviceArea: deviceArea, allowsIndirect: allowsIndirect, usesEventIndex: usesEventIndex,
            nextAvailable: nextAvailable, nextUsed: nextUsed, notifiedUsed: notifiedUsed)
    }

    // As the driver could have set it up: a size of the device's, a vector of the table, rings in memory, and no more
    // chains outstanding than the ring holds. `features` are those the queue's flags may name.
    init(restoring saved: SavedState, maximumSize: UInt16, vectors: Int, features: UInt64, in memory: GuestMemory)
        throws(Failure)
    {
        self.init(maximumSize: maximumSize)
        guard saved.size > 0, saved.size <= maximumSize, saved.size & (saved.size - 1) == 0,
            saved.vector == VirtioPCIFunction.noVector || Int(saved.vector) < vectors,
            !saved.allowsIndirect || features & VirtioPCIFunction.indirectDescriptors != 0,
            !saved.usesEventIndex || features & VirtioPCIFunction.eventIndex != 0,
            saved.nextAvailable &- saved.nextUsed <= saved.size
        else { throw .malformed }
        size = saved.size
        vector = saved.vector
        descriptors = saved.descriptors
        driverArea = saved.driverArea
        deviceArea = saved.deviceArea
        allowsIndirect = saved.allowsIndirect
        usesEventIndex = saved.usesEventIndex
        nextAvailable = saved.nextAvailable
        nextUsed = saved.nextUsed
        notifiedUsed = saved.notifiedUsed
        guard !saved.enabled || isInside(memory) else { throw .malformed }
        enabled = saved.enabled
    }

    // A chain the device took and holds, walked again from its head in the restored memory.
    func heldChain(from head: UInt16, in memory: GuestMemory) throws(Failure) -> Chain {
        guard enabled else { throw .malformed }
        return try chain(from: head, in: memory)
    }

    // Follows a chain's next pointers through the descriptor table, and into one indirect table at its end (2.7.5).
    private func chain(from head: UInt16, in memory: GuestMemory) throws(Failure) -> Chain {
        var chain = Chain(head: head)
        var table = (address: descriptors, count: UInt64(size))
        var isIndirect = false
        var index = head
        var buffers = 0
        while true {
            guard UInt64(index) < table.count else { throw .malformed }
            let entry = table.address + UInt64(index) * 16
            guard let address = memory.load(UInt64.self, at: entry),
                let length = memory.load(UInt32.self, at: entry + 8),
                let flags = memory.load(UInt16.self, at: entry + 12),
                let next = memory.load(UInt16.self, at: entry + 14)
            else { throw .malformed }
            if flags & Self.indirect != 0 {
                // A table of whole descriptors in guest memory, from the ring's own table, without NEXT. Its WRITE
                // flag means nothing (2.7.5.3.2).
                guard allowsIndirect, !isIndirect, flags & Self.next == 0, length > 0, length % 16 == 0,
                    UInt64(length / 16) <= UInt64(size), memory.host(address, count: Int(length)) != nil
                else { throw .malformed }
                table = (address, UInt64(length / 16))
                isIndirect = true
                index = 0
                continue
            }
            buffers += 1
            guard buffers <= Int(size), memory.host(address, count: Int(length)) != nil else { throw .malformed }
            if flags & Self.write != 0 {
                chain.writable.append((address, Int(length)))
            } else {
                guard chain.writable.isEmpty else { throw .malformed }
                chain.readable.append((address, Int(length)))
            }
            guard flags & Self.next != 0 else { return chain }
            index = next
        }
    }

    // Returns chains with the bytes the device wrote into each (2.7.8), with one store of the used index: the driver
    // sees them together, as it must see the buffers of one packet (5.1.6.4.1).
    mutating func putUsed(_ chains: [(chain: Chain, written: Int)], in memory: GuestMemory) {
        guard !chains.isEmpty else { return }
        for (chain, written) in chains {
            let slot = deviceArea + 4 + UInt64(nextUsed % size) * 8
            memory.store(UInt32(chain.head), at: slot)
            memory.store(UInt32(written), at: slot + 4)
            nextUsed &+= 1
        }
        // The driver reads the entries once it sees the index.
        atomicMemoryFence(ordering: .releasing)
        memory.store(nextUsed, at: deviceArea + 2)
    }

    // Whether the chains returned since the last call ask for a notification (2.7.7.2): the driver's flag, or with
    // VIRTIO_F_EVENT_IDX whether the used index passed used_event.
    mutating func needsNotification(in memory: GuestMemory) -> Bool {
        let previous = notifiedUsed
        guard nextUsed != previous else { return false }
        notifiedUsed = nextUsed
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        guard usesEventIndex else {
            return (memory.load(UInt16.self, at: driverArea) ?? 0) & Self.noInterrupt == 0
        }
        let event = memory.load(UInt16.self, at: usedEvent) ?? previous
        return nextUsed &- event &- 1 < nextUsed &- previous
    }

    // Reads the readable part of a chain, as one buffer.
    static func read(_ chain: Chain, from memory: GuestMemory, limit: Int = Int.max) -> Data {
        var data = Data()
        for buffer in chain.readable where data.count < limit {
            data.append(memory.read(buffer.address, count: min(buffer.length, limit - data.count)) ?? Data())
        }
        return data
    }

    // Copies the readable part of a chain into `destination`, as far as it holds; returns how much it copied.
    static func copy(_ chain: Chain, from memory: GuestMemory, into destination: UnsafeMutableRawBufferPointer) -> Int {
        var copied = 0
        for buffer in chain.readable where copied < destination.count {
            let count = min(buffer.length, destination.count - copied)
            guard let source = memory.host(buffer.address, count: count), let base = destination.baseAddress else {
                break
            }
            (base + copied).copyMemory(from: source, byteCount: count)
            copied += count
        }
        return copied
    }

    // Writes into the writable part of a chain, as far as it reaches; returns how much it wrote.
    static func write(_ data: Data, into chain: Chain, of memory: GuestMemory) -> Int {
        data.withUnsafeBytes { write($0, into: chain, at: 0, of: memory) }
    }

    // Writes `bytes` into the writable part of a chain from byte `offset` on, as far as it reaches; returns how much
    // it wrote.
    @discardableResult
    static func write(
        _ bytes: UnsafeRawBufferPointer, into chain: Chain, at offset: Int, of memory: GuestMemory
    ) -> Int {
        var position = 0
        var written = 0
        for buffer in chain.writable where written < bytes.count {
            defer { position += buffer.length }
            let start = offset + written - position
            guard start < buffer.length, let source = bytes.baseAddress else { continue }
            let count = min(buffer.length - start, bytes.count - written)
            guard let target = memory.host(buffer.address + UInt64(start), count: count) else { break }
            target.copyMemory(from: source + written, byteCount: count)
            written += count
        }
        return written
    }
}
