import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The split virtqueue from the device's side, against rings a test writes as a driver would (VIRTIO 1.3, 2.7).
@Suite(.timeLimit(.minutes(1))) struct VirtqueueTests {
    static let base: UInt64 = 0x4000_0000
    static let descriptors = base + 0x1000
    static let driverArea = base + 0x2000
    static let deviceArea = base + 0x3000
    static let tables = base + 0x4000
    static let buffers = base + 0x8000
    static let size: UInt16 = 8

    let memory: GuestMemory

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: Self.base, size: 1 << 20, pointer: pointer)
    }

    func queue(indirect: Bool = true, eventIndex: Bool = false) -> Virtqueue {
        var queue = Virtqueue(maximumSize: 256)
        queue.size = Self.size
        queue.descriptors = Self.descriptors
        queue.driverArea = Self.driverArea
        queue.deviceArea = Self.deviceArea
        queue.allowsIndirect = indirect
        queue.usesEventIndex = eventIndex
        queue.enabled = true
        return queue
    }

    func descriptor(
        _ index: Int, in table: UInt64 = descriptors, address: UInt64, length: Int, flags: UInt16, next: UInt16 = 0
    ) {
        let entry = table + UInt64(index) * 16
        memory.store(address, at: entry)
        memory.store(UInt32(length), at: entry + 8)
        memory.store(flags, at: entry + 12)
        memory.store(next, at: entry + 14)
    }

    // Makes the chains at `heads` available, after those before them.
    func makeAvailable(_ heads: [UInt16], from start: UInt16 = 0) {
        for (offset, head) in heads.enumerated() {
            let slot = (Int(start) + offset) % Int(Self.size)
            memory.store(head, at: Self.driverArea + 4 + UInt64(slot) * 2)
        }
        memory.store(start &+ UInt16(heads.count), at: Self.driverArea + 2)
    }

    // Two direct descriptors, then one that points to a table of a readable and two writable buffers.
    @Test func readsDirectDescriptorsThenAnIndirectTable() throws {
        descriptor(0, address: Self.buffers, length: 12, flags: 1, next: 3)
        descriptor(3, address: Self.buffers + 0x100, length: 20, flags: 1, next: 5)
        descriptor(5, address: Self.tables, length: 48, flags: 4 | 2)
        descriptor(0, in: Self.tables, address: Self.buffers + 0x200, length: 30, flags: 1, next: 2)
        descriptor(2, in: Self.tables, address: Self.buffers + 0x300, length: 40, flags: 2 | 1, next: 1)
        descriptor(1, in: Self.tables, address: Self.buffers + 0x400, length: 50, flags: 2)
        makeAvailable([0])
        var queue = queue()
        let chains = try queue.takeAvailable(from: memory)
        #expect(chains.count == 1)
        #expect(chains.first?.readable.map(\.length) == [12, 20, 30])
        #expect(chains.first?.writable.map(\.address) == [Self.buffers + 0x300, Self.buffers + 0x400])
        #expect(chains.first?.head == 0)
    }

    @Test func refusesIndirectTablesThatAreNotOne() {
        let cases: [(String, () -> Void)] = [
            ("empty", { descriptor(0, address: Self.tables, length: 0, flags: 4) }),
            ("not a whole number of descriptors", { descriptor(0, address: Self.tables, length: 40, flags: 4) }),
            ("longer than the queue", { descriptor(0, address: Self.tables, length: 16 * 9, flags: 4) }),
            ("outside memory", { descriptor(0, address: Self.base + (1 << 20) - 8, length: 16, flags: 4) }),
            ("with NEXT", { descriptor(0, address: Self.tables, length: 16, flags: 4 | 1, next: 1) }),
            (
                "inside another",
                {
                    descriptor(0, address: Self.tables, length: 16, flags: 4)
                    descriptor(0, in: Self.tables, address: Self.tables + 0x100, length: 16, flags: 4)
                }
            ),
        ]
        for (name, write) in cases {
            memory.pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
            descriptor(0, in: Self.tables, address: Self.buffers, length: 8, flags: 0)
            write()
            makeAvailable([0])
            var queue = queue()
            #expect(throws: Virtqueue.Failure.malformed, "\(name)") { try queue.takeAvailable(from: memory) }
        }
        // A driver that did not take VIRTIO_F_INDIRECT_DESC has no tables.
        memory.pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        descriptor(0, in: Self.tables, address: Self.buffers, length: 8, flags: 0)
        descriptor(0, address: Self.tables, length: 16, flags: 4)
        makeAvailable([0])
        var plain = queue(indirect: false)
        #expect(throws: Virtqueue.Failure.malformed) { try plain.takeAvailable(from: memory) }
    }

    // A chain may not be longer than the queue, whether it loops or goes on through a table (2.7.5.3.1).
    @Test func refusesChainsLongerThanTheQueue() {
        descriptor(0, address: Self.buffers, length: 8, flags: 1, next: 1)
        descriptor(1, address: Self.buffers, length: 8, flags: 1, next: 0)
        makeAvailable([0])
        var looping = queue()
        #expect(throws: Virtqueue.Failure.malformed) { try looping.takeAvailable(from: memory) }

        memory.pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        descriptor(0, address: Self.buffers, length: 8, flags: 1, next: 1)
        descriptor(1, address: Self.tables, length: 16 * 8, flags: 4)
        for index in 0..<8 {
            descriptor(
                index, in: Self.tables, address: Self.buffers, length: 8, flags: index < 7 ? 1 : 0,
                next: UInt16(index + 1))
        }
        makeAvailable([0])
        var long = queue()
        #expect(throws: Virtqueue.Failure.malformed, "nine buffers on a queue of eight") {
            try long.takeAvailable(from: memory)
        }
    }

    // A driver has at most the queue's size of chains made available and not yet used, in one pass or over several.
    @Test func refusesMoreChainsThanTheQueueHolds() throws {
        for index in 0..<Int(Self.size) {
            descriptor(index, address: Self.buffers, length: 8, flags: 2)
        }
        makeAvailable([UInt16](0..<8) + [0])
        var once = queue()
        #expect(throws: Virtqueue.Failure.malformed, "nine at once") { try once.takeAvailable(from: memory) }

        makeAvailable([UInt16](0..<8))
        var held = queue()
        let chains = try held.takeAvailable(from: memory)
        #expect(chains.count == 8)
        makeAvailable([0], from: 8)
        #expect(throws: Virtqueue.Failure.malformed, "a ninth while eight are held") {
            try held.takeAvailable(from: memory)
        }

        makeAvailable([UInt16](0..<8))
        var returning = queue()
        let taken = try returning.takeAvailable(from: memory)
        returning.putUsed([(taken[0], 8)], in: memory)
        makeAvailable([0], from: 8)
        #expect(try returning.takeAvailable(from: memory).map(\.head) == [0], "once one came back")
    }

    // With VIRTIO_F_EVENT_IDX the device notifies once the used index passes used_event, for any number of chains
    // returned at once (2.7.7.2).
    @Test func notifiesWhenTheUsedIndexPassesUsedEvent() throws {
        for index in 0..<5 {
            descriptor(index, address: Self.buffers, length: 8, flags: 2)
        }
        makeAvailable([0, 1, 2, 3, 4])
        var queue = queue(eventIndex: true)
        let chains = try queue.takeAvailable(from: memory)
        let usedEvent = Self.driverArea + 4 + UInt64(Self.size) * 2
        var notifications: [Bool] = []
        memory.store(UInt16(1), at: usedEvent)
        queue.putUsed([(chains[0], 8)], in: memory)
        notifications.append(queue.needsNotification(in: memory))
        queue.putUsed([(chains[1], 8)], in: memory)
        notifications.append(queue.needsNotification(in: memory))
        // Three at once, which pass used_event together.
        memory.store(UInt16(3), at: usedEvent)
        queue.putUsed(chains[2...].map { ($0, 8) }, in: memory)
        notifications.append(queue.needsNotification(in: memory))
        notifications.append(queue.needsNotification(in: memory))
        #expect(notifications == [false, true, true, false])
        #expect(memory.load(UInt16.self, at: Self.deviceArea + 2) == 5)
    }

    // After each pass the device asks to be notified of the next chain (2.7.10).
    @Test func asksForTheNextChainAfterEachPass() throws {
        descriptor(0, address: Self.buffers, length: 8, flags: 0)
        descriptor(1, address: Self.buffers, length: 8, flags: 0)
        let availableEvent = Self.deviceArea + 4 + UInt64(Self.size) * 8
        var queue = queue(eventIndex: true)
        let none = try queue.takeAvailable(from: memory)
        #expect(none.isEmpty)
        #expect(memory.load(UInt16.self, at: availableEvent) == 0)
        makeAvailable([0, 1])
        let two = try queue.takeAvailable(from: memory)
        #expect(two.count == 2)
        #expect(memory.load(UInt16.self, at: availableEvent) == 2)
        var plain = self.queue(eventIndex: false)
        memory.store(UInt16(0), at: availableEvent)
        let both = try plain.takeAvailable(from: memory)
        #expect(both.count == 2)
        #expect(memory.load(UInt16.self, at: availableEvent) == 0, "without the feature the field is not the device's")
    }

    // A driver that notifies only when avail_event asks it to, as Linux and Windows drivers do, against a device on
    // another thread that sleeps until notified: no chain waits for a notification that never comes, though the
    // driver keeps making chains available while the device writes avail_event.
    @Test func losesNoNotificationToARace() throws {
        let total = 20_000
        for index in 0..<Int(Self.size) {
            descriptor(index, address: Self.buffers, length: 8, flags: 0)
        }
        let memory = memory
        let notified = DispatchSemaphore(value: 0)
        let taken = Mutex(0)
        let availableEvent = Self.deviceArea + 4 + UInt64(Self.size) * 8
        let device = Thread { [queue = queue(eventIndex: true)] in
            var queue = queue
            while taken.withLock({ $0 }) < total {
                guard notified.wait(timeout: .now() + 5) == .success else { return }
                guard let chains = try? queue.takeAvailable(from: memory) else { return }
                queue.putUsed(chains.map { ($0, 0) }, in: memory)
                taken.withLock { $0 += chains.count }
            }
        }
        device.start()
        var next: UInt16 = 0
        let deadline = Date.now.addingTimeInterval(20)
        for _ in 0..<total {
            // A free entry: the ring holds `size` chains at most. A device left waiting returns none.
            while next &- (memory.load(UInt16.self, at: Self.deviceArea + 2) ?? 0) >= Self.size {
                guard Date.now < deadline else {
                    Issue.record("the device stopped taking chains after \(taken.withLock { $0 })")
                    return
                }
            }
            memory.store(UInt16(next % Self.size), at: Self.driverArea + 4 + UInt64(next % Self.size) * 2)
            atomicMemoryFence(ordering: .releasing)
            let previous = next
            next &+= 1
            memory.store(next, at: Self.driverArea + 2)
            atomicMemoryFence(ordering: .sequentiallyConsistent)
            let event = memory.load(UInt16.self, at: availableEvent) ?? 0
            // vring_need_event (2.7.10.1).
            if next &- event &- 1 < next &- previous { notified.signal() }
        }
        while taken.withLock({ $0 }) < total, Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(taken.withLock { $0 } == total)
    }
}
