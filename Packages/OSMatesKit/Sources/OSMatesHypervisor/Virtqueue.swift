import Foundation
import Synchronization

// A split virtqueue (VIRTIO 1.3, 2.7, whose section numbers these are), from the device's side. Its owner serializes
// the calls.
struct Virtqueue {
    static let maximumSize: UInt16 = 256

    // What the driver set up through the common configuration (4.1.4.3).
    var size = Virtqueue.maximumSize
    var vector: UInt16 = VirtioPCIFunction.noVector
    var enabled = false
    var descriptors: UInt64 = 0
    var driverArea: UInt64 = 0
    var deviceArea: UInt64 = 0
    // The next entry of the available ring the device takes, and of the used ring it fills.
    private var nextAvailable: UInt16 = 0
    private var nextUsed: UInt16 = 0

    // A request: the buffers the driver wrote and those it left for the device, in order, as guest addresses.
    struct Chain {
        var head: UInt16
        var readable: [(address: UInt64, length: Int)] = []
        var writable: [(address: UInt64, length: Int)] = []

        var readableLength: Int { readable.reduce(0) { $0 + $1.length } }
        var writableLength: Int { writable.reduce(0) { $0 + $1.length } }
    }

    enum Failure: Error, Equatable {
        // A chain the driver described wrongly (2.7.5.2): a loop, a buffer outside memory, or a readable buffer
        // after a writable one.
        case malformed
    }

    private static let next: UInt16 = 1
    private static let write: UInt16 = 2
    private static let indirect: UInt16 = 4
    private static let noInterrupt: UInt16 = 1

    // The chains the driver made available since the last call (2.7.13).
    mutating func takeAvailable(from memory: GuestMemory) throws(Failure) -> [Chain] {
        guard enabled, let index = memory.load(UInt16.self, at: driverArea + 2) else { return [] }
        // The ring's entries are read after its index, as the driver wrote them before it.
        atomicMemoryFence(ordering: .acquiring)
        var chains: [Chain] = []
        while nextAvailable != index {
            let slot = driverArea + 4 + UInt64(nextAvailable % size) * 2
            guard let head = memory.load(UInt16.self, at: slot) else { throw .malformed }
            chains.append(try chain(from: head, in: memory))
            nextAvailable &+= 1
        }
        return chains
    }

    // Follows a chain's next pointers through the descriptor table (2.7.5).
    private func chain(from head: UInt16, in memory: GuestMemory) throws(Failure) -> Chain {
        var chain = Chain(head: head)
        var index = head
        for _ in 0..<size {
            guard index < size else { throw .malformed }
            let entry = descriptors + UInt64(index) * 16
            guard let address = memory.load(UInt64.self, at: entry),
                let length = memory.load(UInt32.self, at: entry + 8),
                let flags = memory.load(UInt16.self, at: entry + 12),
                let next = memory.load(UInt16.self, at: entry + 14),
                flags & Self.indirect == 0, memory.host(address, count: Int(length)) != nil
            else { throw .malformed }
            if flags & Self.write != 0 {
                chain.writable.append((address, Int(length)))
            } else {
                guard chain.writable.isEmpty else { throw .malformed }
                chain.readable.append((address, Int(length)))
            }
            guard flags & Self.next != 0 else { return chain }
            index = next
        }
        throw .malformed
    }

    // Returns a chain with the bytes the device wrote into it (2.7.8); false when the driver asked for no interrupt.
    mutating func putUsed(_ chain: Chain, written: Int, in memory: GuestMemory) -> Bool {
        let slot = deviceArea + 4 + UInt64(nextUsed % size) * 8
        memory.store(UInt32(chain.head), at: slot)
        memory.store(UInt32(written), at: slot + 4)
        nextUsed &+= 1
        // The driver reads the entry once it sees the index.
        atomicMemoryFence(ordering: .releasing)
        memory.store(nextUsed, at: deviceArea + 2)
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        let flags = memory.load(UInt16.self, at: driverArea) ?? 0
        return flags & Self.noInterrupt == 0
    }

    // Reads the readable part of a chain, as one buffer.
    static func read(_ chain: Chain, from memory: GuestMemory, limit: Int = Int.max) -> Data {
        var data = Data()
        for buffer in chain.readable where data.count < limit {
            data.append(memory.read(buffer.address, count: min(buffer.length, limit - data.count)) ?? Data())
        }
        return data
    }

    // Writes into the writable part of a chain, as far as it reaches; returns how much it wrote.
    static func write(_ data: Data, into chain: Chain, of memory: GuestMemory) -> Int {
        var written = 0
        for buffer in chain.writable where written < data.count {
            let count = min(buffer.length, data.count - written)
            memory.write(data.subdata(in: written..<written + count), at: buffer.address)
            written += count
        }
        return written
    }
}
