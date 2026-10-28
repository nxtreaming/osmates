import Foundation
import OSMatesTesting

@testable import OSMatesHypervisor

// The split virtqueue from the device's side, against rings and descriptor tables a guest writes (VIRTIO 1.3, 2.7).
// Every chain the queue hands a device lies in RAM, with at most the queue's size of buffers. The target calls the
// queue as VirtioPCIFunction does: it returns only chains it took, with a notification check after, as `complete`
// does, and after a restore walks its held chains again.
enum VirtqueueFuzz {
    static let ramSize = 0x1_0000

    enum Operation: Int, CaseIterable {
        case poke, descriptor, makeAvailable, take, complete, held, access, restore
    }

    static let target = FuzzTarget(
        name: "virtqueue", maximumSize: 4096, words: FuzzRAM.words(size: ramSize) + [0x10, 0x20, 0x8000, 0xFFFF],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let ram = FuzzRAM(size: ramSize)
        var queue = Virtqueue(maximumSize: UInt16(1 << input.choice(9)))
        let size = UInt16(1 << input.choice(9))
        if size <= queue.maximumSize { queue.size = size }
        queue.descriptors = ram.address(&input)
        queue.driverArea = ram.address(&input)
        queue.deviceArea = ram.address(&input)
        queue.allowsIndirect = input.flag()
        queue.usesEventIndex = input.flag()
        // As VirtioPCIFunction enables a queue: only with its rings in RAM.
        queue.enabled = queue.isInside(ram.memory)
        var held: [Virtqueue.Chain] = []
        while !input.isExhausted {
            switch Operation.allCases[input.choice(Operation.allCases.count)] {
            case .poke:
                ram.poke(&input)
            case .descriptor:
                let table = input.flag() ? ram.address(&input) : queue.descriptors
                let entry = table &+ UInt64(input.integer(UInt16.self) % 512) * 16
                ram.memory.store(ram.address(&input), at: entry)
                ram.memory.store(input.flag() ? UInt32(input.byte()) * 16 : input.integer(UInt32.self), at: entry &+ 8)
                ram.memory.store(input.flag() ? UInt16(input.byte() & 7) : input.integer(UInt16.self), at: entry &+ 12)
                ram.memory.store(input.integer(UInt16.self), at: entry &+ 14)
            case .makeAvailable:
                let index = ram.memory.load(UInt16.self, at: queue.driverArea &+ 2) ?? 0
                let count = Int(input.byte() % 8)
                for offset in 0..<count {
                    let slot = UInt64((index &+ UInt16(offset)) % max(1, queue.size))
                    ram.memory.store(input.integer(UInt16.self), at: queue.driverArea &+ 4 &+ slot * 2)
                }
                ram.memory.store(index &+ UInt16(count), at: queue.driverArea &+ 2)
            case .take:
                guard let chains = try? queue.takeAvailable(from: ram.memory) else { continue }
                for chain in chains { check(chain, of: queue, in: ram) }
                held += chains
            case .complete:
                guard !held.isEmpty else { continue }
                let count = min(held.count, Int(input.byte() % 4) + 1)
                let used = held.prefix(count).map { chain in
                    (chain, min(Int(input.integer(UInt32.self)), chain.writableLength))
                }
                held.removeFirst(count)
                queue.putUsed(used, in: ram.memory)
                _ = queue.needsNotification(in: ram.memory)
            case .held:
                let head = held.isEmpty ? input.integer(UInt16.self) : held[input.choice(held.count)].head
                if let chain = try? queue.heldChain(from: head, in: ram.memory) { check(chain, of: queue, in: ram) }
            case .access:
                guard !held.isEmpty else { continue }
                access(held[input.choice(held.count)], &input, in: ram)
            case .restore:
                restore(&queue, &input, in: ram)
                held = held.compactMap { try? queue.heldChain(from: $0.head, in: ram.memory) }
                for chain in held { check(chain, of: queue, in: ram) }
            }
        }
    }

    private static func check(_ chain: Virtqueue.Chain, of queue: Virtqueue, in ram: FuzzRAM) {
        guard chain.head < queue.size else { fatalError("virtqueue: a chain's head outside the queue") }
        guard chain.readable.count + chain.writable.count <= Int(queue.size) else {
            fatalError("virtqueue: a chain of more buffers than the queue's size")
        }
        for buffer in chain.readable + chain.writable where ram.memory.host(buffer.address, count: buffer.length) == nil
        {
            fatalError("virtqueue: a buffer outside RAM")
        }
    }

    private static func access(_ chain: Virtqueue.Chain, _ input: inout FuzzInput, in ram: FuzzRAM) {
        switch input.choice(3) {
        case 0:
            let limit = Int(input.integer(UInt16.self))
            let data = Virtqueue.read(chain, from: ram.memory, limit: limit)
            guard data.count <= min(limit, chain.readableLength) else { fatalError("virtqueue: read past its limit") }
        case 1:
            let destination = UnsafeMutableRawBufferPointer.allocate(
                byteCount: Int(input.integer(UInt16.self) % 4096), alignment: 1)
            defer { destination.deallocate() }
            let copied = Virtqueue.copy(chain, from: ram.memory, into: destination)
            guard copied <= min(destination.count, chain.readableLength) else {
                fatalError("virtqueue: copied past the destination or the chain")
            }
        default:
            let offset = Int(input.integer(UInt16.self))
            let bytes = input.bytes(upTo: 512)
            let written = bytes.withUnsafeBytes { Virtqueue.write($0, into: chain, at: offset, of: ram.memory) }
            guard written <= min(bytes.count, max(0, chain.writableLength - offset)) else {
                fatalError("virtqueue: wrote past the chain")
            }
        }
    }

    // A saved queue as a guest's earlier run could have left it, restored as a snapshot restores it.
    private static func restore(_ queue: inout Virtqueue, _ input: inout FuzzInput, in ram: FuzzRAM) {
        var saved = queue.saved
        switch input.choice(5) {
        case 0: saved.size = input.integer(UInt16.self)
        case 1: saved.descriptors = ram.address(&input)
        case 2: saved.nextAvailable = input.integer(UInt16.self)
        case 3: saved.nextUsed = input.integer(UInt16.self)
        default: saved.enabled = input.flag()
        }
        let features = input.integer(UInt64.self)
        let vectors = Int(input.byte())
        if let restored = try? Virtqueue(
            restoring: saved, maximumSize: queue.maximumSize, vectors: vectors, features: features, in: ram.memory)
        {
            queue = restored
            guard !queue.enabled || queue.isInside(ram.memory) else { fatalError("virtqueue: restored outside RAM") }
        }
    }

    // MARK: - Seeds, as VirtqueueTests drive the queue

    static let descriptors: UInt64 = 0x1000
    static let driverArea: UInt64 = 0x2000
    static let deviceArea: UInt64 = 0x3000
    static let tables: UInt64 = 0x4000
    static let buffers: UInt64 = 0x8000

    struct Program {
        var program = FuzzProgram()

        init(size: Int = 8, indirect: Bool = true, eventIndex: Bool = false) {
            program.choice(8, of: 9)
            program.choice(size.trailingZeroBitCount, of: 9)
            for area in [descriptors, driverArea, deviceArea] {
                program.address(FuzzRAM.base + area)
            }
            program.flag(indirect)
            program.flag(eventIndex)
        }

        mutating func operation(_ operation: Operation) {
            program.choice(operation.rawValue, of: Operation.allCases.count)
        }

        mutating func descriptor(
            _ index: UInt16, in table: UInt64? = nil, address: UInt64, length: UInt32, flags: UInt16, next: UInt16 = 0
        ) {
            operation(.descriptor)
            program.flag(table != nil)
            if let table { program.address(FuzzRAM.base + table) }
            program.integer(index)
            program.address(FuzzRAM.base + address)
            program.flag(false)
            program.integer(length)
            program.flag(false)
            program.integer(flags)
            program.integer(next)
        }

        mutating func makeAvailable(_ heads: [UInt16]) {
            operation(.makeAvailable)
            program.byte(UInt8(heads.count))
            for head in heads { program.integer(head) }
        }

        mutating func complete(_ written: [UInt32]) {
            operation(.complete)
            program.byte(UInt8(written.count - 1))
            for count in written { program.integer(count) }
        }

        mutating func access(_ kind: Int, _ argument: UInt16, _ bytes: [UInt8] = []) {
            operation(.access)
            program.choice(0, of: 1)
            program.choice(kind, of: 3)
            program.integer(argument)
            if kind == 2 { program.bytes(bytes) }
        }
    }

    static var seeds: [FuzzSeed] {
        // Two direct descriptors, then one that points to a table of a readable and two writable buffers.
        var indirect = Program()
        indirect.descriptor(0, address: buffers, length: 12, flags: 1, next: 3)
        indirect.descriptor(3, address: buffers + 0x100, length: 20, flags: 1, next: 5)
        indirect.descriptor(5, address: tables, length: 48, flags: 4 | 2)
        indirect.descriptor(0, in: tables, address: buffers + 0x200, length: 30, flags: 1, next: 2)
        indirect.descriptor(2, in: tables, address: buffers + 0x300, length: 40, flags: 2 | 1, next: 1)
        indirect.descriptor(1, in: tables, address: buffers + 0x400, length: 50, flags: 2)
        indirect.makeAvailable([0])
        indirect.operation(.take)
        indirect.access(0, 1000)
        indirect.access(2, 10, Array(repeating: 0xAB, count: 64))
        indirect.complete([90])

        // VIRTIO_F_EVENT_IDX: two chains, used one at a time against used_event.
        var events = Program(eventIndex: true)
        events.descriptor(0, address: buffers, length: 64, flags: 2)
        events.descriptor(1, address: buffers + 0x40, length: 64, flags: 2)
        events.makeAvailable([0, 1])
        events.operation(.take)
        events.complete([64])
        events.complete([32])

        // A chain held across a save and a restore, walked again.
        var restored = Program()
        restored.descriptor(2, address: buffers, length: 16, flags: 1, next: 4)
        restored.descriptor(4, address: buffers + 0x10, length: 16, flags: 2)
        restored.makeAvailable([2])
        restored.operation(.take)
        restored.operation(.restore)
        restored.program.choice(4, of: 5)
        restored.program.flag(true)
        restored.program.integer(UInt64(1 << 28 | 1 << 29))
        restored.program.byte(2)
        restored.operation(.held)
        restored.program.choice(0, of: 1)
        restored.access(1, 64)

        // A chain whose next pointer loops back to itself.
        var loop = Program(indirect: false)
        loop.descriptor(0, address: buffers, length: 8, flags: 1, next: 1)
        loop.descriptor(1, address: buffers + 8, length: 8, flags: 1, next: 0)
        loop.makeAvailable([0])
        loop.operation(.take)

        return [
            FuzzSeed("indirect-table", indirect.program.bytes), FuzzSeed("event-index", events.program.bytes),
            FuzzSeed("held-across-restore", restored.program.bytes), FuzzSeed("loop", loop.program.bytes),
        ]
    }
}
