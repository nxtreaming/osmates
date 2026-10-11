import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Drives the controller as a driver does, with queues and buffers in a block of host memory posing as guest RAM.
@Suite final class NVMeTests {
    let memory: GuestMemory
    let disk: URL
    let controller: NVMeController
    let signals = Signals()

    final class Signals: Sendable {
        let line = Mutex(false)
        let messages = Mutex<[(UInt64, UInt32)]>([])
    }
    static let base: UInt64 = 0x4000_0000
    static let adminSubmission = base + 0x1000
    static let adminCompletion = base + 0x2000
    static let ioSubmission = base + 0x3000
    static let ioCompletion = base + 0x4000
    static let buffer = base + 0x10000
    static let namespace = UUID(uuidString: "2ED6657D-E927-568B-95E1-2665A8AEA6A2")!

    init() throws {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: Self.base, size: 1 << 20, pointer: pointer)
        disk = FileManager.default.temporaryDirectory.appending(path: "osmates-nvme-\(UUID().uuidString)")
        var contents = Data(count: 1 << 20)
        contents.replaceSubrange(512..<517, with: Data("BLOCK".utf8))
        try contents.write(to: disk)
        let signals = signals
        controller = try NVMeController(
            memory: memory, disk: disk, readOnly: false, serial: "TEST", namespaceUUID: Self.namespace,
            interruptLine: { level in signals.line.withLock { $0 = level } },
            sendMessage: { address, data in signals.messages.withLock { $0.append((address, data)) } })
        controller.writeConfiguration(0b110, at: 0x04, width: 2)
    }

    deinit {
        try? FileManager.default.removeItem(at: disk)
    }

    func register(_ offset: UInt64, _ value: UInt64, width: Int = 4) {
        controller.writeBAR(0, value, at: offset, width: width)
    }

    func enable() {
        register(0x24, 15 << 16 | 15)
        register(0x28, Self.adminSubmission, width: 8)
        register(0x30, Self.adminCompletion, width: 8)
        register(0x14, 1 | 6 << 16 | 4 << 20)
    }

    // Puts a command in a submission queue, rings its doorbell and returns the completion's status.
    func submit(_ words: [UInt32], queue: Int = 0, slot: Int, completion entry: Int? = nil) -> UInt16 {
        place(words, queue: queue, slot: slot)
        register(0x1000 + UInt64(queue * 2 * 4), UInt64(slot + 1))
        let status = completionWord(queue: queue, entry: entry ?? slot)
        #expect(status & 0x1_0000 != 0, "the completion has the phase bit of the first pass")
        return UInt16(status >> 17)
    }

    func place(_ words: [UInt32], queue: Int = 0, slot: Int) {
        var command = Data(count: 64)
        command.withUnsafeMutableBytes { bytes in
            for (index, word) in words.enumerated() {
                bytes.storeBytes(of: word, toByteOffset: index * 4, as: UInt32.self)
            }
        }
        let submission = queue == 0 ? Self.adminSubmission : Self.ioSubmission
        memory.write(command, at: submission + UInt64(slot * 64))
    }

    // The last Dword of a completion entry: its command identifier, phase and status.
    func completionWord(queue: Int = 0, entry: Int) -> UInt32 {
        let completion = queue == 0 ? Self.adminCompletion : Self.ioCompletion
        let data = memory.read(completion + UInt64(entry * 16), count: 16) ?? Data(count: 16)
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) }
    }

    func command(_ opcode: UInt32, id: UInt32, namespace: UInt32 = 0, prp1: UInt64 = 0, _ rest: [UInt32] = [])
        -> [UInt32]
    {
        var words = [UInt32](repeating: 0, count: 16)
        words[0] = opcode | id << 16
        words[1] = namespace
        words[6] = UInt32(truncatingIfNeeded: prp1)
        words[7] = UInt32(truncatingIfNeeded: prp1 >> 32)
        for (index, word) in rest.enumerated() { words[10 + index] = word }
        return words
    }

    @Test func becomesReadyAndIdentifiesItself() {
        enable()
        #expect(controller.readBAR(0, at: 0x1C, width: 4) & 1 == 1)

        #expect(submit(command(0x06, id: 1, prp1: Self.buffer, [1]), slot: 0) == 0)
        let identity = memory.read(Self.buffer, count: 4096) ?? Data()
        #expect(String(decoding: identity[24..<36], as: UTF8.self) == "OSMates NVMe")

        #expect(String(decoding: identity[768..<795], as: UTF8.self) == "nqn.2014-08.org.nvmexpress:")

        #expect(submit(command(0x06, id: 2, namespace: 1, prp1: Self.buffer, [0]), slot: 1) == 0)
        let size = memory.read(Self.buffer, count: 8)?.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        #expect(size == 2048)

        // The Namespace Identification Descriptor list holds the namespace's UUID.
        #expect(submit(command(0x06, id: 3, namespace: 1, prp1: Self.buffer, [3]), slot: 2) == 0)
        let descriptors = memory.read(Self.buffer, count: 20) ?? Data()
        #expect(descriptors[0] == 3 && descriptors[1] == 16)
        #expect(descriptors[4..<20] == Data(withUnsafeBytes(of: Self.namespace.uuid, Array.init)))
    }

    @Test func signalsCompletionsWithMSIXInsteadOfThePin() {
        // The MSI-X capability at 0x40: 32 vectors, the table at 0x2000 and the pending bits at 0x3000 of BAR 0.
        #expect(controller.readConfiguration(at: 0x34, width: 1) == 0x40)
        #expect(controller.readConfiguration(at: 0x40, width: 4) == 0x001F_0011)
        #expect(controller.readConfiguration(at: 0x44, width: 4) == 0x2000)
        controller.writeConfiguration(0x8000, at: 0x42, width: 2)
        controller.writeBAR(0, 0x0802_0040, at: 0x2000, width: 8)
        controller.writeBAR(0, 0x60, at: 0x2008, width: 4)
        enable()

        // Vector 0 starts masked, so the completion's message waits in the pending bits.
        #expect(submit(command(0x06, id: 1, prp1: Self.buffer, [1]), slot: 0) == 0)
        #expect(signals.messages.withLock { $0.isEmpty })
        #expect(controller.readBAR(0, at: 0x3000, width: 8) == 1)
        controller.writeBAR(0, 0, at: 0x200C, width: 4)
        #expect(signals.messages.withLock { $0.map(\.0) } == [0x0802_0040])
        #expect(signals.messages.withLock { $0.map(\.1) } == [0x60])
        #expect(controller.readBAR(0, at: 0x3000, width: 8) == 0)

        #expect(submit(command(0x06, id: 2, prp1: Self.buffer, [1]), slot: 1) == 0)
        #expect(signals.messages.withLock { $0.count } == 2)
        #expect(!signals.line.withLock { $0 }, "the pin stays quiet")
    }

    @Test func keepsAsynchronousEventRequestsOutstanding() {
        enable()
        for slot in 0..<4 {
            place(command(0x0C, id: UInt32(slot)), slot: slot)
        }
        register(0x1000, 4)
        #expect(completionWord(entry: 0) == 0, "no event, so no completion")
        // A fifth request is one more than AERL allows.
        #expect(submit(command(0x0C, id: 4), slot: 4, completion: 0) == 0x105)
        // Log page 0 does not exist; 2, the health log, does.
        #expect(submit(command(0x02, id: 5, prp1: Self.buffer, [0x7F << 16]), slot: 5, completion: 1) == 0x109)
        #expect(submit(command(0x02, id: 6, prp1: Self.buffer, [0x7F << 16 | 2]), slot: 6, completion: 2) == 0)
    }

    @Test func hardwiresTheBARsItLacksToZero() {
        controller.writeConfiguration(0xFFFF_FFFF, at: 0x18, width: 4)
        #expect(controller.readConfiguration(at: 0x18, width: 4) == 0)
        controller.writeConfiguration(0xFFFF_FFFF, at: 0x10, width: 4)
        #expect(controller.readConfiguration(at: 0x10, width: 4) == 0xFFFF_C004)
    }

    @Test func namesUUIDsAsRFC9562Does() {
        let dns = UUID(uuidString: "6BA7B810-9DAD-11D1-80B4-00C04FD430C8")!
        #expect(UUID(name: "www.example.com", namespace: dns) == Self.namespace)
    }

    @Test func readsAndWritesBlocksThroughAnIOQueue() throws {
        enable()
        #expect(submit(command(0x05, id: 1, prp1: Self.ioCompletion, [1 | 15 << 16, 1]), slot: 0) == 0)
        #expect(submit(command(0x01, id: 2, prp1: Self.ioSubmission, [1 | 15 << 16, 1 | 1 << 16]), slot: 1) == 0)

        #expect(submit(command(0x02, id: 3, namespace: 1, prp1: Self.buffer, [1, 0, 0]), queue: 1, slot: 0) == 0)
        #expect(memory.read(Self.buffer, count: 5) == Data("BLOCK".utf8))

        memory.write(Data("WRITTEN".utf8), at: Self.buffer)
        #expect(submit(command(0x01, id: 4, namespace: 1, prp1: Self.buffer, [3, 0, 0]), queue: 1, slot: 1) == 0)
        let written = try FileHandle(forReadingFrom: disk)
        try written.seek(toOffset: 3 * 512)
        #expect(try written.read(upToCount: 7) == Data("WRITTEN".utf8))
        // A read past the namespace's end fails.
        #expect(submit(command(0x02, id: 5, namespace: 1, prp1: Self.buffer, [2048, 0, 0]), queue: 1, slot: 2) != 0)
    }
}

@Suite struct FirmwareConfigurationTests {
    let memory: GuestMemory

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 16, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 16)
        memory = GuestMemory(base: 0x4000_0000, size: 1 << 16, pointer: pointer)
    }

    func select(_ device: FirmwareConfiguration, _ selector: UInt16) {
        device.write(UInt64(selector.byteSwapped), at: 0x08, width: 2)
    }

    @Test func readsTheSignatureAndTheFileDirectory() {
        let device = FirmwareConfiguration(
            base: 0x0902_0000, memory: memory, files: [.init(name: "etc/ramfb", data: Data(count: 28))])
        select(device, 0x0000)
        #expect(device.read(at: 0, width: 4) == UInt64(UInt32(littleEndian: 0x554D_4551)))
        select(device, 0x0019)
        let count = (0..<4).map { _ in UInt8(device.read(at: 0, width: 1)) }
        #expect(count == [0, 0, 0, 1])
    }

    @Test func writesAFileByDMAAndConfiguresTheDisplay() {
        let ramfb = Ramfb(memory: memory)
        let device = FirmwareConfiguration(base: 0x0902_0000, memory: memory, files: [ramfb.file])
        var configuration = Data()
        for field: UInt32 in [0, 0x4000_1000, 0x3432_5258, 0, 64, 32, 256] {
            configuration.append(contentsOf: field.bigEndianBytes)
        }
        memory.write(configuration, at: 0x4000_0100)
        // Select the first file, and write 28 bytes from 0x4000_0100.
        var request = Data()
        for field: UInt32 in [0x0020_0000 | 0x08 | 0x10, 28, 0, 0x4000_0100] {
            request.append(contentsOf: field.bigEndianBytes)
        }
        memory.write(request, at: 0x4000_0000)

        device.write(UInt64(0x4000_0000).byteSwapped, at: 0x10, width: 8)

        #expect(memory.read(0x4000_0000, count: 4) == Data(count: 4))
        #expect(ramfb.mode == Ramfb.Mode(address: 0x4000_1000, width: 64, height: 32, stride: 256))
        #expect(ramfb.image()?.width == 64)
    }
}
