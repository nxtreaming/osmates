import Foundation
import Synchronization

@testable import OSMatesHypervisor

// Drives a virtio PCI function as a driver does (VIRTIO 1.3): the initialization of 3.1.1, split virtqueues in a block
// of host memory posing as guest RAM, and chains of direct or indirect descriptors. The interrupts the function
// raises are counted.
final class VirtioDriver {
    static let base: UInt64 = 0x4000_0000
    static let memorySize = 32 << 20

    // The pin's level and the messages' data.
    final class Interrupts: Sendable {
        let line = Mutex(false)
        let messages = Mutex<[UInt32]>([])
    }

    let memory: GuestMemory
    let interrupts = Interrupts()
    private(set) var device: VirtioPCIFunction?
    // The BAR and offset where the structures start, as the common configuration's capability tells (4.1.4.3).
    private(set) var structuresBAR = 0
    private(set) var structures: UInt64 = 0
    private var rings: [Ring] = []
    // The buffers of each chain made available, by queue and head.
    private var chains: [Int: [UInt16: [Buffer]]] = [:]
    // Where the next buffer goes, from 1 MiB on; the rings are below it.
    private var heap = base + 0x10_0000

    struct Ring {
        var size: UInt16
        var descriptors: UInt64
        var driverArea: UInt64
        var deviceArea: UInt64
        var nextDescriptor: UInt16 = 0
        var nextAvailable: UInt16 = 0
        var lastUsed: UInt16 = 0
    }

    // A buffer of a chain: its guest address and length.
    struct Buffer {
        var address: UInt64
        var length: Int
    }

    init(memorySize: Int = VirtioDriver.memorySize) {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: memorySize, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: memorySize)
        memory = GuestMemory(base: Self.base, size: UInt64(memorySize), pointer: pointer)
    }

    deinit {
        memory.pointer.deallocate()
    }

    var interruptSender: (line: @Sendable (Bool) -> Void, message: @Sendable (UInt64, UInt32) -> Void) {
        let interrupts = interrupts
        return (
            { level in interrupts.line.withLock { $0 = level } },
            { _, data in interrupts.messages.withLock { $0.append(data) } }
        )
    }

    var line: Bool { interrupts.line.withLock { $0 } }
    var messages: [UInt32] { interrupts.messages.withLock { $0 } }

    func attach(_ device: VirtioPCIFunction) {
        self.device = device
        // Memory decoding and bus mastering, and BAR 0 where the firmware would put it.
        device.writeConfiguration(0b110, at: 0x04, width: 2)
        device.writeConfiguration(0x1000_0000, at: 0x10, width: 4)
        (structuresBAR, structures) = Self.structures(of: device)
    }

    // A restored device in the place of the one the driver set up, as a machine restored from a saved state has it:
    // its configuration space came back with its state (ADR-0064).
    func takeUp(_ device: VirtioPCIFunction) {
        self.device = device
        (structuresBAR, structures) = Self.structures(of: device)
    }

    static func structures(of device: VirtioPCIFunction) -> (bar: Int, offset: UInt64) {
        var offset = Int(device.readConfiguration(at: 0x34, width: 1))
        while offset != 0 {
            if device.readConfiguration(at: offset, width: 1) == 0x09,
                device.readConfiguration(at: offset + 3, width: 1) == 1
            {
                return (
                    Int(device.readConfiguration(at: offset + 4, width: 1)),
                    device.readConfiguration(at: offset + 8, width: 4)
                )
            }
            offset = Int(device.readConfiguration(at: offset + 1, width: 1))
        }
        return (0, 0)
    }

    func common(_ offset: UInt64, width: Int = 4) -> UInt64 {
        device?.readBAR(structuresBAR, at: structures + offset, width: width) ?? 0
    }

    func setCommon(_ offset: UInt64, _ value: UInt64, width: Int = 4) {
        device?.writeBAR(structuresBAR, value, at: structures + offset, width: width)
    }

    func configuration(_ offset: UInt64, width: Int) -> UInt64 {
        common(0x2000 + offset, width: width)
    }

    // Reading the ISR status clears it.
    func interruptStatus() -> UInt64 {
        common(0x1000, width: 1)
    }

    var offeredFeatures: UInt64 {
        setCommon(0x00, 0)
        let low = common(0x04)
        setCommon(0x00, 1)
        return low | common(0x04) << 32
    }

    // The initialization sequence of 3.1.1, with each queue at the size given; `vectors` turns MSI-X on, with a vector
    // for the configuration and one for each queue, all unmasked. `ready` false stops before DRIVER_OK.
    func start(features: UInt64, queueSizes: [UInt16], vectors: Bool = false, ready: Bool = true) {
        setCommon(0x14, 0, width: 1)
        setCommon(0x14, 1, width: 1)
        setCommon(0x14, 3, width: 1)
        setCommon(0x08, 0)
        setCommon(0x0C, features & 0xFFFF_FFFF)
        setCommon(0x08, 1)
        setCommon(0x0C, features >> 32)
        setCommon(0x14, 11, width: 1)
        rings = []
        for (index, size) in queueSizes.enumerated() {
            let descriptors = Self.base + UInt64(index) * 0x8000
            let ring = Ring(
                size: size, descriptors: descriptors, driverArea: descriptors + 0x4000,
                deviceArea: descriptors + 0x5000)
            rings.append(ring)
            setCommon(0x16, UInt64(index), width: 2)
            setCommon(0x18, UInt64(size), width: 2)
            setCommon(0x20, ring.descriptors, width: 8)
            setCommon(0x28, ring.driverArea, width: 8)
            setCommon(0x30, ring.deviceArea, width: 8)
            if vectors { setCommon(0x1A, UInt64(index + 1), width: 2) }
            setCommon(0x1C, 1, width: 2)
        }
        if vectors {
            setCommon(0x10, 0, width: 2)
            for vector in 0...queueSizes.count {
                setCommon(0x4000 + UInt64(vector) * 16, 0x0802_0040)
                setCommon(0x4008 + UInt64(vector) * 16, UInt64(100 + vector))
                setCommon(0x400C + UInt64(vector) * 16, 0)
            }
            device?.writeConfiguration(0x8000, at: 0x42, width: 2)
        }
        if ready { setCommon(0x14, 15, width: 1) }
    }

    func allocate(_ length: Int) -> UInt64 {
        let address = heap
        heap += UInt64((length + 15) & ~15)
        precondition(heap <= Self.base + memory.size, "the test ran out of guest memory")
        return address
    }

    // Bytes `allocate` still has.
    var available: Int {
        Int(Self.base + memory.size - heap)
    }

    // A readable buffer holding `bytes`.
    func buffer(_ bytes: [UInt8]) -> Buffer {
        let address = allocate(bytes.count)
        memory.write(Data(bytes), at: address)
        return Buffer(address: address, length: bytes.count)
    }

    // An empty buffer for the device to write.
    func room(_ length: Int) -> Buffer {
        Buffer(address: allocate(length), length: length)
    }

    // Makes a chain available on `queue` without notifying the device, as one entry of the ring or, with `indirect`,
    // as a table that one entry points to. Returns the chain's head.
    @discardableResult
    func post(on queue: Int, readable: [Buffer] = [], writable: [Buffer] = [], indirect: Bool = false) -> UInt16 {
        let entries = readable.map { ($0, UInt16(0)) } + writable.map { ($0, UInt16(2)) }
        let head: UInt16
        if indirect {
            let table = allocate(entries.count * 16)
            for (index, (buffer, flags)) in entries.enumerated() {
                let last = index == entries.count - 1
                writeDescriptor(
                    at: table + UInt64(index) * 16, buffer.address, buffer.length, flags | (last ? 0 : 1),
                    UInt16(index + 1))
            }
            head = takeDescriptor(on: queue)
            writeDescriptor(
                at: rings[queue].descriptors + UInt64(head) * 16, table, entries.count * 16, 4, 0)
        } else {
            let indices = entries.map { _ in takeDescriptor(on: queue) }
            for (position, (buffer, flags)) in entries.enumerated() {
                let last = position == entries.count - 1
                writeDescriptor(
                    at: rings[queue].descriptors + UInt64(indices[position]) * 16, buffer.address, buffer.length,
                    flags | (last ? 0 : 1), last ? 0 : indices[position + 1])
            }
            head = indices[0]
        }
        chains[queue, default: [:]][head] = readable + writable
        let ring = rings[queue]
        memory.store(head, at: ring.driverArea + 4 + UInt64(ring.nextAvailable % ring.size) * 2)
        rings[queue].nextAvailable &+= 1
        memory.store(rings[queue].nextAvailable, at: ring.driverArea + 2)
        return head
    }

    func notify(_ queue: Int) {
        setCommon(0x3000 + UInt64(queue) * 4, UInt64(queue), width: 2)
    }

    // The chains the device returned on `queue` since the last call, with the bytes it wrote into each.
    func used(on queue: Int) -> [(head: UInt16, written: Int)] {
        let ring = rings[queue]
        let index = memory.load(UInt16.self, at: ring.deviceArea + 2) ?? 0
        var entries: [(head: UInt16, written: Int)] = []
        while rings[queue].lastUsed != index {
            let slot = ring.deviceArea + 4 + UInt64(rings[queue].lastUsed % ring.size) * 8
            entries.append(
                (
                    UInt16(memory.load(UInt32.self, at: slot) ?? 0),
                    Int(memory.load(UInt32.self, at: slot + 4) ?? 0)
                ))
            rings[queue].lastUsed &+= 1
        }
        return entries
    }

    // The buffers of the chain whose head is `head`.
    func buffers(ofChain head: UInt16, on queue: Int) -> [Buffer] {
        chains[queue]?[head] ?? []
    }

    func usedIndex(on queue: Int) -> UInt16 {
        memory.load(UInt16.self, at: usedIndexAddress(on: queue)) ?? 0
    }

    func usedIndexAddress(on queue: Int) -> UInt64 {
        rings[queue].deviceArea + 2
    }

    // used_event, which tells the device when to notify (2.7.7), and avail_event, which the device writes (2.7.10).
    func setUsedEvent(_ value: UInt16, on queue: Int) {
        memory.store(value, at: rings[queue].driverArea + 4 + UInt64(rings[queue].size) * 2)
    }

    func availableEvent(on queue: Int) -> UInt16 {
        memory.load(UInt16.self, at: rings[queue].deviceArea + 4 + UInt64(rings[queue].size) * 8) ?? 0
    }

    func read(_ buffer: Buffer, count: Int? = nil) -> [UInt8] {
        [UInt8](memory.read(buffer.address, count: count ?? buffer.length) ?? Data())
    }

    private func takeDescriptor(on queue: Int) -> UInt16 {
        defer { rings[queue].nextDescriptor = (rings[queue].nextDescriptor + 1) % rings[queue].size }
        return rings[queue].nextDescriptor
    }

    private func writeDescriptor(at entry: UInt64, _ address: UInt64, _ length: Int, _ flags: UInt16, _ next: UInt16) {
        memory.store(address, at: entry)
        memory.store(UInt32(length), at: entry + 8)
        memory.store(flags, at: entry + 12)
        memory.store(next, at: entry + 14)
    }
}
