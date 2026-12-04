import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Commands run off the thread that rings, so every check of guest memory waits for them, a few seconds at most.
@Suite(.timeLimit(.minutes(1))) final class NVMeTests {
    let memory: GuestMemory
    let storage: ScriptedBlockStorage
    private(set) var controller: NVMeController
    let signals = Signals()
    let stalls = Stalls()
    // Commands placed in each submission queue, entries read from each completion queue, and their sizes.
    private var placed: [Int: Int] = [:]
    private var read: [Int: Int] = [:]
    private var sizes: [Int: (submission: Int, completion: Int)] = [0: (16, 16)]
    private var nextIdentifier: UInt32 = 1

    // The pin's level and the messages sent; while `holdsMessages`, a message waits before it is sent.
    final class Signals: @unchecked Sendable {
        // Everything is guarded by `condition`.
        private let condition = NSCondition()
        private var level = false
        private var sent: [(address: UInt64, data: UInt32)] = []
        private var holds = false

        var line: Bool { condition.withLock { level } }
        var messages: [(address: UInt64, data: UInt32)] { condition.withLock { sent } }

        var holdsMessages: Bool {
            get { condition.withLock { holds } }
            set {
                condition.withLock {
                    holds = newValue
                    condition.broadcast()
                }
            }
        }

        func setLine(_ level: Bool) {
            condition.withLock { self.level = level }
        }

        func send(_ address: UInt64, _ data: UInt32) {
            condition.withLock {
                let deadline = Date.now.addingTimeInterval(5)
                while holds, condition.wait(until: deadline) {}
                sent.append((address, data))
            }
        }
    }

    final class Stalls: Sendable {
        let paths = Mutex<[String]>([])
        let recoveries = Mutex(0)
    }

    static let base: UInt64 = 0x4000_0000
    static let memorySize = 2 << 20
    static let adminSubmission = base + 0x1000
    static let adminCompletion = base + 0x2000
    static let buffer = base + 0x10_0000
    static let lists = base + 0x0C_0000
    static let namespace = UUID(uuidString: "2ED6657D-E927-568B-95E1-2665A8AEA6A2") ?? UUID()
    static let subsystem = UUID(uuidString: "8F0C2B4A-6D1E-5A73-9B2C-4E5F60718293") ?? UUID()

    static func submissionBase(_ queue: Int) -> UInt64 {
        queue == 0 ? adminSubmission : base + 0x1_0000 + UInt64(queue) * 0x4000
    }

    static func completionBase(_ queue: Int) -> UInt64 {
        queue == 0 ? adminCompletion : base + 0x1_2000 + UInt64(queue) * 0x4000
    }

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: Self.memorySize, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: Self.memorySize)
        memory = GuestMemory(base: Self.base, size: UInt64(Self.memorySize), pointer: pointer)
        let storage = ScriptedBlockStorage()
        storage.store(Array("BLOCK".utf8), at: 512)
        self.storage = storage
        controller = Self.makeController(memory: memory, storage: storage, signals: signals, stalls: stalls)
    }

    deinit {
        storage.openEverything()
        controller.close()
        memory.pointer.deallocate()
    }

    static func makeController(
        memory: GuestMemory, storage: any BlockStorage, signals: Signals, stalls: Stalls
    ) -> NVMeController {
        let controller = NVMeController(
            memory: memory, storage: storage, serial: "TEST", namespaceUUID: namespace, subsystemUUID: subsystem,
            interruptLine: { signals.setLine($0) }, sendMessage: { signals.send($0, $1) },
            retryInterval: .milliseconds(10),
            stalled: { path in stalls.paths.withLock { $0.append(path) } },
            recovered: { stalls.recoveries.withLock { $0 += 1 } })
        // Memory decoding and bus mastering.
        controller.writeConfiguration(0b110, at: 0x04, width: 2)
        return controller
    }

    // MARK: - Driver

    func register(_ offset: UInt64, _ value: UInt64, width: Int = 4) {
        controller.writeBAR(0, value, at: offset, width: width)
    }

    var status: UInt64 { controller.readBAR(0, at: 0x1C, width: 4) }

    func enable() {
        register(0x24, 15 << 16 | 15)
        register(0x28, Self.adminSubmission, width: 8)
        register(0x30, Self.adminCompletion, width: 8)
        register(0x14, 1 | 6 << 16 | 4 << 20)
    }

    // Clears CC.EN, waits for CSTS.RDY to follow, and starts over with fresh queues.
    func resetAndEnable() {
        register(0x14, 0)
        #expect(eventually { status & 1 == 0 })
        startOver()
    }

    // Forgets the queues of before a reset and enables the controller again.
    func startOver() {
        placed = [:]
        read = [:]
        sizes = [0: (16, 16)]
        memory.write(Data(count: 0x2_0000), at: Self.adminSubmission)
        enable()
    }

    // What StorNVMe does once a command times out: clears CC.EN, then reads CSTS every 10 ms for CAP.TO, in units of
    // 500 ms. True when CSTS.RDY cleared in that time.
    func resetsAsStorNVMeDoes() -> Bool {
        let timeout = Double(controller.readBAR(0, at: 0x00, width: 8) >> 24 & 0xFF) * 0.5
        register(0x14, 0)
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            if status & 1 == 0 { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    // A write of block 1 that the host holds, with `byte` in every byte of it.
    func holdAWrite(of byte: UInt8 = 0xAA) {
        memory.write(Data(repeating: byte, count: 512), at: Self.buffer)
        storage.hold(offset: 512)
        place(io(0x01, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .write(offset: 512, count: 512) })
    }

    // A write the host holds, left running by a reset, with the controller enabled again and queue 1 made again.
    func abandonAWrite(of byte: UInt8 = 0xAA) {
        enable()
        createQueues(1)
        holdAWrite(of: byte)
        resetAndEnable()
        createQueues(1)
    }

    // Lets a call the host held return, and the controller do what follows it.
    func letTheHostReturn(_ offset: UInt64 = 512) {
        storage.open(offset: offset)
        #expect(storage.waitUntilNothingWaits())
        settle()
    }

    func eventually(_ condition: () -> Bool) -> Bool {
        let deadline = Date.now.addingTimeInterval(5)
        while !condition() {
            guard Date.now < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return true
    }

    // Lets work that was scheduled run before checking that it did nothing.
    func settle() {
        Thread.sleep(forTimeInterval: 0.05)
    }

    func command(
        _ opcode: UInt32, namespace: UInt32 = 0, prp1: UInt64 = 0, prp2: UInt64 = 0, _ rest: [UInt32] = []
    ) -> [UInt32] {
        var words = [UInt32](repeating: 0, count: 16)
        words[0] = opcode | nextIdentifier << 16
        nextIdentifier += 1
        words[1] = namespace
        words[6] = UInt32(truncatingIfNeeded: prp1)
        words[7] = UInt32(truncatingIfNeeded: prp1 >> 32)
        words[8] = UInt32(truncatingIfNeeded: prp2)
        words[9] = UInt32(truncatingIfNeeded: prp2 >> 32)
        for (index, word) in rest.enumerated() { words[10 + index] = word }
        return words
    }

    // A read (02h) or write (01h) of `count` blocks from `block`.
    func io(
        _ opcode: UInt32, block: UInt64, count: Int = 1, prp1: UInt64 = buffer, prp2: UInt64 = 0,
        forceUnitAccess: Bool = false
    ) -> [UInt32] {
        command(
            opcode, namespace: 1, prp1: prp1, prp2: prp2,
            [
                UInt32(truncatingIfNeeded: block), UInt32(truncatingIfNeeded: block >> 32),
                UInt32(count - 1) | (forceUnitAccess ? 1 << 30 : 0),
            ])
    }

    // Puts a command in the queue's next slot without ringing.
    func place(_ words: [UInt32], queue: Int = 0) {
        var command = Data(count: 64)
        command.withUnsafeMutableBytes { bytes in
            for (index, word) in words.enumerated() {
                bytes.storeBytes(of: word, toByteOffset: index * 4, as: UInt32.self)
            }
        }
        let slot = placed[queue, default: 0]
        memory.write(
            command, at: Self.submissionBase(queue) + UInt64(slot % sizes[queue, default: (16, 16)].submission * 64))
        placed[queue] = slot + 1
    }

    func ring(_ queue: Int = 0) {
        register(
            0x1000 + UInt64(queue * 8), UInt64(placed[queue, default: 0] % sizes[queue, default: (16, 16)].submission))
    }

    struct Completion: Equatable {
        var result: UInt32
        var head: Int
        var submission: Int
        var identifier: UInt16
        var status: UInt16
    }

    // The completion queue's entry at `index`, if its phase tag is the one of pass `pass`.
    func entry(_ queue: Int, at index: Int, pass: Int = 0) -> Completion? {
        let address = Self.completionBase(queue) + UInt64(index * 16)
        guard let words = memory.read(address, count: 16) else { return nil }
        let word = { (offset: Int) in
            words.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        }
        guard (word(12) >> 16 & 1 == 1) == pass.isMultiple(of: 2) else { return nil }
        return Completion(
            result: word(0), head: Int(word(8) & 0xFFFF), submission: Int(word(8) >> 16),
            identifier: UInt16(truncatingIfNeeded: word(12)), status: UInt16(word(12) >> 17))
    }

    // Waits for the queue's next entry; `releasing` writes its head doorbell after, as a driver does.
    func next(_ queue: Int = 0, releasing: Bool = true) -> Completion? {
        let count = read[queue, default: 0]
        let size = sizes[queue, default: (16, 16)].completion
        var found: Completion?
        guard
            eventually({
                found = entry(queue, at: count % size, pass: count / size)
                return found != nil
            })
        else { return nil }
        read[queue] = count + 1
        if releasing { releaseHead(queue) }
        return found
    }

    func releaseHead(_ queue: Int = 0) {
        let size = sizes[queue, default: (16, 16)].completion
        register(0x1000 + UInt64(queue * 8 + 4), UInt64(read[queue, default: 0] % size))
    }

    // Places, rings and waits for the completion.
    func submit(_ words: [UInt32], queue: Int = 0) -> Completion? {
        place(words, queue: queue)
        ring(queue)
        return next(queue)
    }

    func run(_ words: [UInt32], queue: Int = 0) -> UInt16? {
        submit(words, queue: queue)?.status
    }

    func admin(_ words: [UInt32]) -> UInt16? {
        run(words)
    }

    func result(_ words: [UInt32]) -> UInt32? {
        submit(words)?.result
    }

    // A call with side effects stays out of the expectation, which may evaluate its parts more than once.
    func expectResult(
        _ words: [UInt32], _ expected: UInt32, _ comment: Comment? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let answer = result(words)
        #expect(answer == expected, comment, sourceLocation: sourceLocation)
    }

    func nextStatus(_ queue: Int = 0, releasing: Bool = true) -> UInt16? {
        next(queue, releasing: releasing)?.status
    }

    func createQueues(
        _ id: Int, submissionSize: Int = 16, completionSize: Int = 16, vector: Int = 1, interrupts: Bool = true
    ) {
        let flags: UInt32 = 1 | (interrupts ? 0b10 : 0) | UInt32(vector) << 16
        #expect(
            admin(command(0x05, prp1: Self.completionBase(id), [UInt32(id) | UInt32(completionSize - 1) << 16, flags]))
                == 0)
        #expect(
            admin(
                command(
                    0x01, prp1: Self.submissionBase(id),
                    [UInt32(id) | UInt32(submissionSize - 1) << 16, 1 | UInt32(id) << 16]))
                == 0)
        sizes[id] = (submissionSize, completionSize)
    }

    func bytes(at address: UInt64, count: Int) -> [UInt8] {
        Array(memory.read(address, count: count) ?? Data())
    }

    // Storage bytes that tell their offset apart.
    func pattern(_ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0 * 7 + $0 / 251) }
    }

    func writeEntries(_ entries: [UInt64], at address: UInt64) {
        var data = Data()
        for entry in entries {
            withUnsafeBytes(of: entry.littleEndian) { data.append(contentsOf: $0) }
        }
        memory.write(data, at: address)
    }

    func waitForStatus(_ value: UInt64, mask: UInt64) -> Bool {
        eventually { status & mask == value }
    }

    // Turns MSI-X on, with `vector` unmasked and its data 0x60 plus the vector; vector 0 stays masked.
    func useVector(_ vector: Int) {
        controller.writeConfiguration(0x8000, at: 0x42, width: 2)
        let entry = 0x2000 + UInt64(vector) * 16
        controller.writeBAR(0, 0x0802_0040, at: entry, width: 8)
        controller.writeBAR(0, 0x60 + UInt64(vector), at: entry + 8, width: 4)
        controller.writeBAR(0, 0, at: entry + 12, width: 4)
    }

    func messages(of vector: Int) -> Int {
        signals.messages.filter { $0.data == 0x60 + UInt32(vector) }.count
    }

    // Closes the controller on a thread of its own, which leaves the group once that returned.
    func closeOnAThread() -> DispatchGroup {
        let closing = DispatchGroup()
        closing.enter()
        let controller = controller
        Thread {
            controller.close()
            closing.leave()
        }.start()
        return closing
    }

    // MARK: - Identity and registers

    @Test func becomesReadyAndIdentifiesItself() {
        enable()
        #expect(status & 1 == 1)

        #expect(admin(command(0x06, prp1: Self.buffer, [1])) == 0)
        let identity = memory.read(Self.buffer, count: 4096) ?? Data()
        // VID and SSVID are the configuration header's vendor and subsystem vendor; the IEEE OUI is 0 (ADR-0057).
        func word(_ offset: Int) -> UInt64 { UInt64(identity[offset]) | UInt64(identity[offset + 1]) << 8 }
        #expect(word(0) == controller.readConfiguration(at: 0x00, width: 2) && word(0) == 0x1B36)
        #expect(word(2) == controller.readConfiguration(at: 0x2C, width: 2) && word(2) == 0x1AF4)
        #expect(identity[73..<76].allSatisfy { $0 == 0 })
        #expect(String(decoding: identity[24..<36], as: UTF8.self) == "OSMates NVMe")
        let qualifiedName = "nqn.2014-08.org.nvmexpress:uuid:8f0c2b4a-6d1e-5a73-9b2c-4e5f60718293"
        #expect(String(decoding: identity[768..<768 + qualifiedName.utf8.count], as: UTF8.self) == qualifiedName)
        #expect(identity[(768 + qualifiedName.utf8.count)..<1024].allSatisfy { $0 == 0 }, "NUL-terminated")
        #expect(identity[525] == 0b111, "a volatile write cache, flushed for the broadcast namespace too")
        #expect(identity[111] == 1, "an I/O controller")
        #expect(identity[260] == 0b0011, "one firmware slot, read only")

        #expect(admin(command(0x06, namespace: 1, prp1: Self.buffer, [0])) == 0)
        let size = memory.read(Self.buffer, count: 8)?.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        #expect(size == 2048)

        // The Namespace Identification Descriptor list holds the namespace's UUID.
        #expect(admin(command(0x06, namespace: 1, prp1: Self.buffer, [3])) == 0)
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
        #expect(admin(command(0x06, prp1: Self.buffer, [1])) == 0)
        #expect(eventually { controller.readBAR(0, at: 0x3000, width: 8) == 1 })
        #expect(signals.messages.isEmpty)
        controller.writeBAR(0, 0, at: 0x200C, width: 4)
        #expect(signals.messages.map(\.address) == [0x0802_0040])
        #expect(signals.messages.map(\.data) == [0x60])
        #expect(controller.readBAR(0, at: 0x3000, width: 8) == 0)

        #expect(admin(command(0x06, prp1: Self.buffer, [1])) == 0)
        #expect(eventually { signals.messages.count == 2 })
        #expect(!signals.line, "the pin stays quiet")
    }

    @Test func keepsAsynchronousEventRequestsOutstanding() {
        enable()
        for _ in 0..<4 {
            place(command(0x0C))
        }
        // A fifth request is one more than AERL allows; it is the first to complete.
        place(command(0x0C))
        ring()
        #expect(nextStatus() == 0x105)
        #expect(entry(0, at: 1) == nil, "no event, so no completion")
        // Log page 0 does not exist; 2, the health log, does.
        #expect(admin(command(0x02, prp1: Self.buffer, [0x7F << 16])) == 0x109)
        #expect(admin(command(0x02, prp1: Self.buffer, [0x7F << 16 | 2])) == 0)
        // A log page larger than a transfer may be is refused, not allocated.
        #expect(admin(command(0x02, prp1: Self.buffer, [0xFFFF_0002, 0xFFFF])) == 0x02)
    }

    @Test func hardwiresTheBARsItLacksToZero() {
        controller.writeConfiguration(0xFFFF_FFFF, at: 0x18, width: 4)
        #expect(controller.readConfiguration(at: 0x18, width: 4) == 0)
        controller.writeConfiguration(0xFFFF_FFFF, at: 0x10, width: 4)
        #expect(controller.readConfiguration(at: 0x10, width: 4) == 0xFFFF_C004)
    }

    @Test func namesUUIDsAsRFC9562Does() throws {
        let dns = try #require(UUID(uuidString: "6BA7B810-9DAD-11D1-80B4-00C04FD430C8"))
        #expect(UUID(name: "www.example.com", namespace: dns) == Self.namespace)
    }

    @Test func ignoresInvalidDoorbellValues() {
        enable()
        place(command(0x06, prp1: Self.buffer, [1]))
        register(0x1000, 16)
        register(0x1000 + 5 * 8, 1)
        register(0x1004, 16)
        settle()
        #expect(entry(0, at: 0) == nil, "a tail of the queue's size takes nothing")
        // A head past the posted entries would make the empty queue look full, and hold the next entry.
        register(0x1004, 1)
        ring()
        #expect(nextStatus() == 0)
    }

    // MARK: - Transfers

    // End to end, on an image file.
    @Test func readsAndWritesBlocksThroughAnIOQueue() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "osmates-nvme-\(UUID().uuidString)")
        var contents = Data(count: 1 << 20)
        contents.replaceSubrange(512..<517, with: Data("BLOCK".utf8))
        try contents.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        controller.close()
        controller = Self.makeController(
            memory: memory, storage: try FileBlockStorage(url: file, readOnly: false), signals: signals,
            stalls: stalls)
        enable()
        createQueues(1)

        #expect(run(io(0x02, block: 1), queue: 1) == 0)
        #expect(memory.read(Self.buffer, count: 5) == Data("BLOCK".utf8))

        memory.write(Data("WRITTEN".utf8), at: Self.buffer)
        #expect(run(io(0x01, block: 3), queue: 1) == 0)
        let written = try FileHandle(forReadingFrom: file)
        try written.seek(toOffset: 3 * 512)
        #expect(try written.read(upToCount: 7) == Data("WRITTEN".utf8))
        #expect(run(command(0x00, namespace: 1), queue: 1) == 0)
        // A read past the namespace's end fails.
        #expect(run(io(0x02, block: 2048), queue: 1) == 0x80)
    }

    // A bundle deleted once its machine stopped is freed by the trash, not by the worker's exit (ADR-0053).
    @Test func letsGoOfItsImageWhenClosed() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "osmates-nvme-\(UUID().uuidString)")
        try Data(count: 1 << 20).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        controller.close()
        controller = Self.makeController(
            memory: memory, storage: try FileBlockStorage(url: file, readOnly: false), signals: signals,
            stalls: stalls)
        enable()
        createQueues(1)
        #expect(run(io(0x01, block: 1), queue: 1) == 0)
        #expect(try Self.descriptors(of: file) == 1)
        controller.close()
        #expect(try Self.descriptors(of: file) == 0)
    }

    static func descriptors(of file: URL) throws -> Int {
        let path = try #require(realpath(file.path, nil))
        defer { free(path) }
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return (0..<getdtablesize()).count { descriptor in
            fcntl(descriptor, F_GETPATH, &name) != -1 && strcmp(name, path) == 0
        }
    }

    @Test func processesCommandsOffTheDoorbellThread() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        // The doorbell returned while the read waits at its gate.
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) })
        #expect(entry(1, at: 0) == nil)
        storage.open(offset: 512)
        #expect(nextStatus(1) == 0)
        #expect(memory.read(Self.buffer, count: 5) == Data("BLOCK".utf8))
    }

    @Test func runsQueuesInParallel() {
        enable()
        createQueues(1)
        createQueues(2, vector: 2)
        storage.hold(offset: 512)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) })
        #expect(run(io(0x02, block: 2, prp1: Self.buffer + 0x1000), queue: 2) == 0)
        #expect(entry(1, at: 0) == nil)
        storage.open(offset: 512)
        #expect(nextStatus(1) == 0)
    }

    @Test func completesOutOfOrderWithinAQueue() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        let first = io(0x02, block: 1)
        let second = io(0x02, block: 2, prp1: Self.buffer + 0x1000)
        place(first, queue: 1)
        place(second, queue: 1)
        ring(1)
        let early = next(1, releasing: false)
        #expect(early?.identifier == UInt16(second[0] >> 16))
        #expect(early?.head == 2 && early?.submission == 1)
        storage.open(offset: 512)
        let late = next(1)
        #expect(late?.identifier == UInt16(first[0] >> 16))
        #expect(late?.head == 2, "SQHD never goes back")
    }

    @Test func togglesThePhaseOnEachPass() {
        enable()
        createQueues(1, submissionSize: 2, completionSize: 2)
        for pass in 0..<3 {
            #expect(run(io(0x02, block: UInt64(pass)), queue: 1) == 0, "pass \(pass)")
        }
        // The third entry went to slot 0 again, with the phase tag of the second pass.
        #expect(entry(1, at: 0, pass: 1) != nil)
    }

    // Each entry posted after a head doorbell gets its own message.
    @Test func holdsCompletionsWhileTheCompletionQueueIsFull() {
        useVector(1)
        enable()
        createQueues(1, submissionSize: 4, completionSize: 2)
        for block in 1...3 {
            place(io(0x02, block: UInt64(block), prp1: Self.buffer + UInt64(block) * 0x1000), queue: 1)
        }
        ring(1)
        #expect(nextStatus(1, releasing: false) == 0)
        #expect(storage.waitForOperations(3))
        settle()
        #expect(entry(1, at: 1) == nil, "a queue of two holds one entry")
        #expect(messages(of: 1) == 1)
        releaseHead(1)
        #expect(next(1, releasing: false) != nil)
        #expect(eventually { messages(of: 1) == 2 })
        settle()
        #expect(entry(1, at: 0, pass: 1) == nil)
        releaseHead(1)
        #expect(next(1) != nil, "the third after the second head doorbell")
        #expect(eventually { messages(of: 1) == 3 })
    }

    @Test func signalsOnceForABatch() {
        useVector(1)
        enable()
        createQueues(1, vector: 1)
        for block in 1...8 {
            storage.hold(offset: UInt64(block) * 512)
            place(io(0x02, block: UInt64(block), prp1: Self.buffer + UInt64(block) * 0x1000), queue: 1)
        }
        ring(1)
        #expect(storage.waitForGate({ if case .read = $0 { true } else { false } }, count: 8))
        signals.holdsMessages = true
        for block in 1...8 {
            storage.open(offset: UInt64(block) * 512)
        }
        #expect(eventually { (0..<8).allSatisfy { entry(1, at: $0) != nil } })
        signals.holdsMessages = false
        #expect(eventually { !signals.messages.isEmpty })
        settle()
        #expect(messages(of: 1) == 1, "the seven that came while it was sent wait for the driver's head doorbell")
    }

    // Until the driver writes the head doorbell it is taking entries, so later ones send no interrupt (5.21.1.8).
    @Test func waitsForTheHeadDoorbellBeforeTheNextInterrupt() {
        useVector(1)
        enable()
        createQueues(1, vector: 1)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        #expect(nextStatus(1, releasing: false) == 0)
        #expect(eventually { messages(of: 1) == 1 })
        place(io(0x02, block: 2), queue: 1)
        ring(1)
        #expect(nextStatus(1, releasing: false) == 0)
        settle()
        #expect(messages(of: 1) == 1)

        register(0x100C, 1)
        #expect(eventually { messages(of: 1) == 2 }, "the second entry is past the head the driver wrote")
        releaseHead(1)
        settle()
        #expect(messages(of: 1) == 2)
        #expect(run(io(0x02, block: 3), queue: 1) == 0)
        #expect(eventually { messages(of: 1) == 3 })
    }

    // NVMe recommends not delaying the interrupts of commands that fail (5.21.1.8).
    @Test func signalsAFailureAtOnce() {
        useVector(1)
        enable()
        createQueues(1, vector: 1)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        #expect(nextStatus(1, releasing: false) == 0)
        place(command(0x02, namespace: 2), queue: 1)
        ring(1)
        #expect(nextStatus(1, releasing: false) == 0x0B)
        #expect(eventually { messages(of: 1) == 2 })
    }

    @Test func keepsInterruptCoalescingValues() {
        enable()
        #expect(admin(command(0x09, [0x08, 2 << 8 | 3])) == 0)
        expectResult(command(0x0A, [0x08]), 2 << 8 | 3)
        #expect(admin(command(0x09, [0x09, 5])) == 0x02, "no I/O completion queue has vector 5")
        createQueues(1, vector: 1)
        #expect(admin(command(0x09, [0x09, 1 << 16 | 1])) == 0)
        expectResult(command(0x0A, [0x09, 1]), 1 << 16 | 1)

        resetAndEnable()
        expectResult(command(0x0A, [0x08]), 0)
        createQueues(1, vector: 1)
        expectResult(command(0x0A, [0x09, 1]), 1)
    }

    // MARK: - Durability

    @Test func flushesWithFullSynchronization() {
        enable()
        createQueues(1)
        storage.holdSyncs(true)
        place(command(0x00, namespace: 0xFFFF_FFFF), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .sync })
        #expect(entry(1, at: 0) == nil)
        storage.holdSyncs(false)
        #expect(nextStatus(1) == 0)
        #expect(storage.syncs == 1)
        #expect(run(command(0x00, namespace: 2), queue: 1) == 0x0B)
    }

    // Flushes that follow a write the running sync may not hold share the next sync.
    @Test func groupsConcurrentFlushes() {
        enable()
        createQueues(1)
        storage.holdSyncs(true)
        place(command(0x00, namespace: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .sync })
        #expect(run(io(0x01, block: 1), queue: 1) == 0)
        place(command(0x00, namespace: 1), queue: 1)
        place(command(0x00, namespace: 1), queue: 1)
        ring(1)
        #expect(eventually { controller.group.waiting == 2 })
        storage.holdSyncs(false)
        for _ in 0..<3 {
            #expect(nextStatus(1) == 0)
        }
        #expect(storage.syncs == 2, "one for the first flush, one shared by the two that came after the write")
        #expect(storage.operations == [.sync, .write(offset: 512, count: 512), .sync])
    }

    @Test func neverAnswersAFlushWithASyncThatStartedBeforeAWriteItFollows() {
        enable()
        createQueues(1)
        storage.holdSyncs(true)
        #expect(run(io(0x01, block: 1), queue: 1) == 0)
        place(command(0x00, namespace: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .sync })
        #expect(run(io(0x01, block: 2), queue: 1) == 0)
        place(command(0x00, namespace: 1), queue: 1)
        ring(1)
        #expect(eventually { controller.group.waiting == 1 })
        storage.allowSyncs(1)
        #expect(nextStatus(1) == 0)
        #expect(storage.waitForGate { $0 == .sync })
        settle()
        #expect(entry(1, at: 3) == nil, "the second flush waits for the second sync")
        storage.allowSyncs(1)
        #expect(nextStatus(1) == 0)
        #expect(
            storage.operations == [
                .write(offset: 512, count: 512), .sync, .write(offset: 1024, count: 512), .sync,
            ])
    }

    // What a flush promises is already on permanent storage when nothing changed the image since a sync went through.
    @Test func flushesAnImageNothingChangedWithoutASync() {
        enable()
        createQueues(1)
        #expect(run(io(0x01, block: 1), queue: 1) == 0)
        #expect(run(command(0x00, namespace: 1), queue: 1) == 0)
        #expect(storage.syncs == 1)
        #expect(run(command(0x00, namespace: 1), queue: 1) == 0)
        #expect(run(io(0x02, block: 1), queue: 1) == 0)
        #expect(run(io(0x02, block: 1, forceUnitAccess: true), queue: 1) == 0)
        #expect(run(command(0x00, namespace: 0xFFFF_FFFF), queue: 1) == 0)
        #expect(storage.syncs == 1, "reads change nothing")

        #expect(run(deallocation([(block: 8, count: 8)]), queue: 1) == 0)
        #expect(run(command(0x00, namespace: 1), queue: 1) == 0)
        #expect(storage.syncs == 2, "a deallocation changes the image")
        storage.failNext("write", with: EIO)
        #expect(run(io(0x01, block: 3), queue: 1) == 0x280)
        #expect(run(command(0x00, namespace: 1), queue: 1) == 0)
        #expect(storage.syncs == 3, "a write that failed may still have changed it")
    }

    // A sync that failed proves nothing, so the next flush syncs again.
    @Test func syncsAgainAfterAFailedFlush() {
        enable()
        createQueues(1)
        #expect(run(io(0x01, block: 1), queue: 1) == 0)
        storage.failNext("sync", with: EIO)
        #expect(run(command(0x00, namespace: 1), queue: 1) == 0x280)
        #expect(run(command(0x00, namespace: 1), queue: 1) == 0)
        #expect(storage.syncs == 2)
    }

    @Test func synchronizesForceUnitAccess() {
        enable()
        createQueues(1)
        #expect(run(io(0x01, block: 1, forceUnitAccess: true), queue: 1) == 0)
        #expect(storage.operations == [.write(offset: 512, count: 512), .sync])
        #expect(run(io(0x01, block: 2), queue: 1) == 0)
        #expect(storage.operations.last == .write(offset: 1024, count: 512), "a plain write is not synced")
        #expect(run(io(0x02, block: 3, forceUnitAccess: true), queue: 1) == 0)
        #expect(storage.operations.suffix(2) == [.sync, .read(offset: 1536, count: 512)])
    }

    @Test func synchronizesEveryWriteWithTheCacheOff() {
        enable()
        createQueues(1)
        #expect(admin(command(0x09, [0x06, 0])) == 0)
        expectResult(command(0x0A, [0x06]), 0)
        #expect(run(io(0x01, block: 1), queue: 1) == 0)
        #expect(storage.operations == [.write(offset: 512, count: 512), .sync])
    }

    @Test func reportsMediaErrors() {
        enable()
        createQueues(1)
        storage.failNext("read", with: EIO)
        #expect(run(io(0x02, block: 1), queue: 1) == 0x281)
        storage.failNext("write", with: EIO)
        #expect(run(io(0x01, block: 1), queue: 1) == 0x280)
        storage.failNext("sync", with: EIO)
        #expect(run(command(0x00, namespace: 1), queue: 1) == 0x280)
    }

    // What a Windows stop watches for progress (ADR-0060).
    @Test func countsTheBytesOfWritesThatWentThrough() {
        enable()
        createQueues(1)

        #expect(run(io(0x02, block: 1), queue: 1) == 0)
        #expect(controller.bytesWritten == 0, "reads do not count")
        #expect(run(io(0x01, block: 1, count: 2), queue: 1) == 0)
        #expect(controller.bytesWritten == 1024)
        storage.failNext("write", with: EIO)
        #expect(run(io(0x01, block: 4), queue: 1) == 0x280)
        #expect(controller.bytesWritten == 1024, "a failed write does not count")
    }

    // MARK: - Checks

    @Test func refusesLBARangesThatOverflow() {
        enable()
        createQueues(1)
        #expect(run(io(0x02, block: 0xFFFF_FFFF_FFFF_FFF0, count: 32), queue: 1) == 0x80)
        #expect(run(io(0x02, block: 2047, count: 2), queue: 1) == 0x80)
        #expect(run(io(0x02, block: 2047), queue: 1) == 0)
        #expect(run(io(0x02, block: 0, count: 257), queue: 1) == 0x02, "more than MDTS")
    }

    @Test func acceptsAListPointerWithAnOffset() {
        enable()
        createQueues(1)
        storage.store(pattern(12288), at: 0)
        let pages: [UInt64] = [Self.buffer, Self.buffer + 0x3000, Self.buffer + 0x6000]
        writeEntries(Array(pages.dropFirst()), at: Self.lists + 256)
        #expect(run(io(0x02, block: 0, count: 24, prp1: pages[0], prp2: Self.lists + 256), queue: 1) == 0)
        let data = pages.flatMap { bytes(at: $0, count: 4096) }
        #expect(data == pattern(12288))
    }

    @Test func chainsAListThatStartsAtAnOffset() {
        enable()
        createQueues(1)
        let length = 128 << 10
        storage.store(pattern(length), at: 0)
        // A first page from offset 512, then 32 pages, every other one, through two list pages.
        let first = Self.buffer + 0x200
        let pages = (1...32).map { Self.buffer + UInt64($0) * 0x2000 }
        let second = Self.lists + 0x2000
        writeEntries(Array(pages.prefix(30)) + [second], at: Self.lists + 3848)
        writeEntries(Array(pages.suffix(2)), at: second)
        let status = run(io(0x02, block: 0, count: 256, prp1: first, prp2: Self.lists + 3848), queue: 1)
        #expect(status == 0)
        var data = bytes(at: first, count: 4096 - 0x200)
        for page in pages {
            data += bytes(at: page, count: min(4096, length - data.count))
        }
        #expect(data == pattern(length))
    }

    @Test func refusesPRPOffsetsWhereTheSpecForbidsThem() {
        enable()
        createQueues(1)
        writeEntries([Self.buffer + 0x1010, Self.buffer + 0x2000], at: Self.lists)
        #expect(
            run(io(0x02, block: 0, count: 24, prp1: Self.buffer, prp2: Self.lists), queue: 1) == 0x13,
            "a list entry with an offset")
        writeEntries([Self.lists + 0x1008], at: Self.lists + 4088)
        #expect(
            run(io(0x02, block: 0, count: 24, prp1: Self.buffer, prp2: Self.lists + 4088), queue: 1)
                == 0x13, "a pointer to the next list with an offset")
        #expect(
            run(io(0x02, block: 0, count: 16, prp1: Self.buffer, prp2: Self.buffer + 0x1200), queue: 1)
                == 0x13, "PRP2 as data with an offset")
        #expect(
            run(io(0x02, block: 0, count: 16, prp1: Self.buffer, prp2: 0x1000), queue: 1) == 0x04,
            "PRP2 outside memory")
        #expect(run(io(0x02, block: 0, prp1: Self.buffer + 2), queue: 1) == 0x13, "PRP1 not dword aligned")
    }

    @Test func endsListsThatPointBackAtThemselves() {
        enable()
        createQueues(1)
        storage.store(pattern(12288), at: 0)
        // The list's only slot points at the start of its own page, which holds the two data pages.
        writeEntries([Self.lists], at: Self.lists + 4088)
        writeEntries([Self.buffer + 0x2000, Self.buffer + 0x4000], at: Self.lists)
        #expect(run(io(0x02, block: 0, count: 24, prp1: Self.buffer, prp2: Self.lists + 4088), queue: 1) == 0)
        let data = [Self.buffer, Self.buffer + 0x2000, Self.buffer + 0x4000].flatMap { bytes(at: $0, count: 4096) }
        #expect(data == pattern(12288))
    }

    // One host call for the whole transfer, through the thread's buffer, onto each page of the PRP list.
    @Test func movesAWholeTransferThroughItsPRPs() throws {
        enable()
        createQueues(1)
        let length = 128 << 10
        storage.store(pattern(length), at: 0)
        let pages = (0..<32).map { Self.buffer + UInt64($0) * 0x2000 }
        writeEntries(Array(pages.dropFirst()), at: Self.lists)
        #expect(run(io(0x02, block: 0, count: 256, prp1: pages[0], prp2: Self.lists), queue: 1) == 0)
        #expect(pages.flatMap { bytes(at: $0, count: 4096) } == pattern(length))
        #expect(storage.operations == [.read(offset: 0, count: length)])

        writeEntries((1..<32).map { Self.buffer + UInt64($0) * 0x1000 }, at: Self.lists)
        let ranges = try NVMeController.ranges(length: length, prp1: Self.buffer, prp2: Self.lists, in: memory).get()
        #expect(ranges.parts.count == 1 && ranges.count == length, "adjacent pages are one range")
    }

    @Test func validatesQueueCreation() {
        enable()
        func createCompletion(_ id: UInt32, size: UInt32 = 16, flags: UInt32 = 0b11, base: UInt64? = nil) -> UInt16? {
            admin(command(0x05, prp1: base ?? Self.completionBase(Int(id)), [id | (size - 1) << 16, flags]))
        }
        #expect(createCompletion(1, size: 1) == 0x102)
        #expect(createCompletion(1, size: 1025) == 0x102)
        #expect(createCompletion(65) == 0x101)
        #expect(createCompletion(0) == 0x101)
        #expect(createCompletion(1, flags: 0b11 | 32 << 16) == 0x108)
        #expect(createCompletion(1, flags: 0b10) == 0x02, "queues are contiguous")
        #expect(createCompletion(1, base: Self.completionBase(1) + 0x200) == 0x13)
        #expect(createCompletion(1, base: 0x1000) == 0x02, "outside memory")
        #expect(createCompletion(1) == 0)
        #expect(createCompletion(1) == 0x101, "in use")
        #expect(admin(command(0x01, prp1: Self.submissionBase(1), [1 | 15 << 16, 1 | 2 << 16])) == 0x100)
        #expect(admin(command(0x01, prp1: Self.submissionBase(1), [1 | 15 << 16, 1])) == 0x101, "the admin queue")
        #expect(admin(command(0x01, prp1: Self.submissionBase(1), [1 | 15 << 16, 1 | 65 << 16])) == 0x101)
        #expect(admin(command(0x01, prp1: Self.submissionBase(1), [0 | 15 << 16, 1 | 1 << 16])) == 0x101)
        #expect(admin(command(0x01, prp1: Self.submissionBase(1), [1 | 15 << 16, 1 | 1 << 16])) == 0)
    }

    @Test func refusesDeletingACompletionQueueInUse() {
        enable()
        createQueues(1)
        #expect(admin(command(0x04, [1])) == 0x10C)
        #expect(admin(command(0x00, [1])) == 0)
        #expect(admin(command(0x04, [1])) == 0)
        #expect(admin(command(0x04, [1])) == 0x101)
    }

    @Test func deletesASubmissionQueueAfterItsCommands() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) })
        place(command(0x00, [1]))
        ring()
        settle()
        #expect(entry(0, at: read[0, default: 0]) == nil, "the deletion waits for the read")
        storage.open(offset: 512)
        #expect(nextStatus() == 0)
        #expect(entry(1, at: 0)?.status == 0, "the read completed first")
    }

    @Test func dropsTheHeldEntriesOfADeletedSubmissionQueue() {
        enable()
        createQueues(1, submissionSize: 4, completionSize: 2)
        place(io(0x02, block: 1), queue: 1)
        place(io(0x02, block: 2, prp1: Self.buffer + 0x1000), queue: 1)
        ring(1)
        #expect(nextStatus(1, releasing: false) == 0)
        #expect(storage.waitForOperations(2))
        settle()
        #expect(admin(command(0x00, [1])) == 0)
        releaseHead(1)
        settle()
        #expect(entry(1, at: 1) == nil, "the entry that waited for room went with its queue")
    }

    @Test func answersAbortAsNotAborted() {
        enable()
        let answer = submit(command(0x08, [1 << 16]))
        #expect(answer?.status == 0 && answer?.result == 1)
    }

    @Test func allocatesTheQueuesAsked() {
        enable()
        #expect(admin(command(0x09, [0x07, 0xFFFF])) == 0x02)
        expectResult(command(0x09, [0x07, 3 << 16 | 3]), 3 << 16 | 3)
        expectResult(command(0x09, [0x07, 9 << 16 | 9]), 3 << 16 | 3, "fixed until a reset")
        expectResult(command(0x0A, [0x07]), 3 << 16 | 3)
        #expect(admin(command(0x05, prp1: Self.completionBase(5), [5 | 15 << 16, 0b11])) == 0x101)
        createQueues(1)
        #expect(admin(command(0x09, [0x07, 3 << 16 | 3])) == 0x0C)

        resetAndEnable()
        expectResult(command(0x0A, [0x07]), 63 << 16 | 63)
    }

    // EDK2 creates two queue pairs of two entries, polled, without setting their number.
    @Test func createsQueuesWithoutSettingTheirNumber() {
        enable()
        createQueues(1, submissionSize: 2, completionSize: 2, vector: 0, interrupts: false)
        createQueues(2, submissionSize: 2, completionSize: 2, vector: 0, interrupts: false)
        #expect(run(io(0x02, block: 1), queue: 1) == 0)
        #expect(memory.read(Self.buffer, count: 5) == Data("BLOCK".utf8))
        #expect(signals.messages.isEmpty)
    }

    // MARK: - Reset and shutdown

    // A host call that never returns in time does not keep CSTS.RDY set past CAP.TO (ADR-0052).
    @Test func clearsReadyWithinItsTimeoutWhileATransferIsStuck() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) })
        #expect(resetsAsStorNVMeDoes())
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) }, "the read still waits on the host")
    }

    @Test func startsAgainWhileATransferIsStuck() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) })
        #expect(resetsAsStorNVMeDoes())
        startOver()
        #expect(status & 1 == 1)
        createQueues(1)
        #expect(admin(command(0x06, prp1: Self.buffer, [1])) == 0)
        #expect(run(io(0x02, block: 2, prp1: Self.buffer + 0x1000), queue: 1) == 0)
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) }, "block 1's read is still held")
    }

    // The driver uses the read's buffer again once the controller is reset; the read's late data stays out of it.
    @Test func leavesGuestMemoryAloneAfterAReset() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) })
        resetAndEnable()
        createQueues(1)
        memory.write(Data(pattern(512)), at: Self.buffer)
        letTheHostReturn()
        #expect(bytes(at: Self.buffer, count: 512) == pattern(512))
        #expect(entry(1, at: 0) == nil, "nothing in the old queue or the new one at its place")
    }

    @Test func writesWhatTheCommandHeldWhenItStarted() {
        enable()
        createQueues(1)
        holdAWrite(of: 0xAA)
        resetAndEnable()
        memory.write(Data(repeating: 0xBB, count: 512), at: Self.buffer)
        letTheHostReturn()
        #expect(storage.contents(at: 512, count: 512) == [UInt8](repeating: 0xAA, count: 512))
    }

    @Test func ordersALaterWriteAfterOneAResetLeftRunning() {
        abandonAWrite(of: 0xAA)
        memory.write(Data(repeating: 0xBB, count: 512), at: Self.buffer)
        place(io(0x01, block: 1), queue: 1)
        ring(1)
        settle()
        #expect(storage.operations == [.write(offset: 512, count: 512)], "the later write waits off the host")
        #expect(entry(1, at: 0) == nil)
        storage.open(offset: 512)
        #expect(nextStatus(1) == 0)
        #expect(storage.operations == [.write(offset: 512, count: 512), .write(offset: 512, count: 512)])
        #expect(storage.contents(at: 512, count: 512) == [UInt8](repeating: 0xBB, count: 512))
    }

    @Test func readsBlocksOfAnAbandonedWriteOnceItEnds() {
        abandonAWrite(of: 0xAA)
        place(io(0x02, block: 0, count: 4, prp1: Self.buffer + 0x1000), queue: 1)
        ring(1)
        settle()
        #expect(storage.operations == [.write(offset: 512, count: 512)], "the read waits off the host")
        #expect(entry(1, at: 0) == nil)
        storage.open(offset: 512)
        #expect(nextStatus(1) == 0)
        #expect(storage.operations.last == .read(offset: 0, count: 2048))
        #expect(bytes(at: Self.buffer + 0x1000 + 512, count: 512) == [UInt8](repeating: 0xAA, count: 512))
    }

    @Test func letsOtherBlocksPassAnAbandonedWrite() {
        abandonAWrite()
        #expect(run(io(0x02, block: 4, prp1: Self.buffer + 0x1000), queue: 1) == 0)
        #expect(run(io(0x01, block: 4, prp1: Self.buffer + 0x2000), queue: 1) == 0)
        #expect(storage.waitForGate { $0 == .write(offset: 512, count: 512) }, "the abandoned write is still held")
    }

    @Test func dropsACommandThatWaitedThroughASecondReset() {
        abandonAWrite(of: 0xAA)
        memory.write(Data(repeating: 0xBB, count: 512), at: Self.buffer)
        place(io(0x01, block: 1), queue: 1)
        ring(1)
        settle()
        resetAndEnable()
        letTheHostReturn()
        #expect(storage.operations == [.write(offset: 512, count: 512)], "the later write never reaches the image")
        #expect(storage.contents(at: 512, count: 512) == [UInt8](repeating: 0xAA, count: 512))
        #expect(entry(0, at: 0) == nil && entry(1, at: 0) == nil)
    }

    // The write that waited for an abandoned one is resumed while every thread is taken, and a reset comes before it
    // gets one: it never reaches the image, and its blocks are free again.
    @Test func dropsAResumedWriteAfterAReset() {
        enable()
        createQueues(1)
        holdAWrite(of: 0xAA)
        resetAndEnable()
        createQueues(1, submissionSize: 64, completionSize: 64)
        memory.write(Data(repeating: 0xBB, count: 512), at: Self.buffer)
        place(io(0x01, block: 1), queue: 1)
        let reads = Array(100..<100 + UInt64(NVMeController.threads))
        for block in reads.dropLast() {
            storage.hold(offset: block * 512)
            place(io(0x02, block: block, prp1: Self.buffer + 0x1000), queue: 1)
        }
        ring(1)
        #expect(
            storage.waitForGate({ if case .read = $0 { true } else { false } }, count: NVMeController.threads - 1))
        // A pass that waits for a thread, ahead of the write's job once the abandoned write returns.
        let last = reads[reads.count - 1]
        storage.hold(offset: last * 512)
        place(io(0x02, block: last, prp1: Self.buffer + 0x1000), queue: 1)
        ring(1)
        storage.open(offset: 512)
        #expect(storage.waitForGate { $0 == .read(offset: last * 512, count: 512) })
        resetAndEnable()
        storage.open(offset: reads[0] * 512)
        createQueues(1)
        #expect(run(io(0x02, block: 1, prp1: Self.buffer + 0x2000), queue: 1) == 0)
        #expect(bytes(at: Self.buffer + 0x2000, count: 512) == [UInt8](repeating: 0xAA, count: 512))
        #expect(storage.operations.filter { $0 == .write(offset: 512, count: 512) }.count == 1)
    }

    // A machine reset goes on while the host holds a read (PCI.swift's reset, HypervisorMachine's restart).
    @Test func resetsTheFunctionWhileATransferIsStuck() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) })
        let reset = DispatchGroup()
        reset.enter()
        let controller = controller
        Thread {
            controller.reset()
            reset.leave()
        }.start()
        #expect(reset.wait(timeout: .now() + 2) == .success, "the reset does not wait for the read")
        #expect(status == 0)
        letTheHostReturn()
        #expect(entry(1, at: 0) == nil)
        #expect(bytes(at: Self.buffer, count: 5) == [0, 0, 0, 0, 0])
    }

    // A read with FUA waits for a sync, not a thread, so CSTS.RDY clears first and the read must never start.
    @Test func dropsAReadWhoseSyncOutlastsAReset() {
        enable()
        createQueues(1)
        storage.holdSyncs(true)
        place(io(0x02, block: 1, forceUnitAccess: true), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .sync })
        register(0x14, 0)
        #expect(waitForStatus(0, mask: 1))
        storage.holdSyncs(false)
        settle()
        #expect(storage.operations == [.sync])
        #expect(bytes(at: Self.buffer, count: 5) == [0, 0, 0, 0, 0], "guest memory the driver took back")
        #expect(entry(1, at: 0) == nil)
    }

    @Test func finishesShutdownAfterDrainingAndSynchronizing() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(io(0x01, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .write(offset: 512, count: 512) })
        register(0x14, 1 | 6 << 16 | 4 << 20 | 1 << 14)
        #expect(status & 0b1100 == 0b0100)
        settle()
        #expect(status & 0b1100 == 0b0100, "the write still runs")
        storage.open(offset: 512)
        #expect(waitForStatus(0b1000, mask: 0b1100))
        #expect(storage.operations == [.write(offset: 512, count: 512), .sync])
    }

    // CC.SHN waits on its own queue, so a reset after it does not wait for the host either.
    @Test func clearsReadyWhileAShutdownWaitsForTheHost() {
        enable()
        createQueues(1)
        holdAWrite()
        register(0x14, 1 | 6 << 16 | 4 << 20 | 1 << 14)
        #expect(status & 0b1100 == 0b0100)
        #expect(resetsAsStorNVMeDoes())
        #expect(storage.waitForGate { $0 == .write(offset: 512, count: 512) }, "the write is still held")
    }

    @Test func reportsShutdownCompleteOnlyAfterParkedWrites() {
        abandonAWrite()
        place(io(0x01, block: 1), queue: 1)
        ring(1)
        settle()
        register(0x14, 1 | 6 << 16 | 4 << 20 | 1 << 14)
        settle()
        #expect(status & 0b1100 == 0b0100, "the later write waits for the abandoned one")
        storage.open(offset: 512)
        #expect(nextStatus(1) == 0)
        #expect(waitForStatus(0b1000, mask: 0b1100))
        #expect(
            storage.operations == [.write(offset: 512, count: 512), .write(offset: 512, count: 512), .sync])
    }

    @Test func closesWhileAShutdownWaitsForAWrite() {
        enable()
        createQueues(1)
        holdAWrite()
        register(0x14, 1 | 6 << 16 | 4 << 20 | 1 << 14)
        let closing = closeOnAThread()
        settle()
        storage.open(offset: 512)
        #expect(closing.wait(timeout: .now() + 5) == .success)
        let operations = storage.operations
        settle()
        #expect(storage.operations == operations, "nothing reaches the image once the close returned")
    }

    @Test func closesOnceAShutdownsSyncEnds() {
        enable()
        storage.holdSyncs(true)
        register(0x14, 1 | 6 << 16 | 4 << 20 | 1 << 14)
        #expect(storage.waitForGate { $0 == .sync })
        let closing = closeOnAThread()
        settle()
        #expect(closing.wait(timeout: .now()) == .timedOut, "the close waits for the sync")
        storage.holdSyncs(false)
        #expect(closing.wait(timeout: .now() + 5) == .success)
        settle()
        #expect(storage.operations == [.sync])
        #expect(status & 0b1100 == 0b0100, "the shutdown never completes once the close began")
    }

    @Test func keepsShuttingDownWhileTheHostDiskIsFull() {
        enable()
        storage.fill(writes: false, syncs: true)
        register(0x14, 1 | 6 << 16 | 4 << 20 | 1 << 14)
        #expect(eventually { stalls.paths.withLock { $0 } == [storage.path] })
        #expect(eventually { storage.syncs >= 3 }, "tried again")
        #expect(status & 0b1100 == 0b0100)
        storage.fill(writes: false, syncs: false)
        #expect(waitForStatus(0b1000, mask: 0b1100))
        #expect(eventually { stalls.recoveries.withLock { $0 } == 1 })
    }

    // MARK: - A full volume

    @Test func holdsWritesWhileTheHostDiskIsFull() {
        enable()
        createQueues(1)
        storage.fill(writes: true, syncs: true)
        memory.write(Data("HELD".utf8), at: Self.buffer)
        place(io(0x01, block: 4), queue: 1)
        ring(1)
        #expect(eventually { stalls.paths.withLock { $0 } == [storage.path] })
        #expect(eventually { storage.operations.count >= 3 }, "tried again")
        #expect(entry(1, at: 0) == nil)
        storage.fill(writes: false, syncs: false)
        #expect(nextStatus(1) == 0)
        #expect(storage.contents(at: 2048, count: 4) == Array("HELD".utf8))
        #expect(eventually { stalls.recoveries.withLock { $0 } == 1 })
    }

    @Test func holdsFlushesWhileTheHostDiskIsFull() {
        enable()
        createQueues(1)
        storage.fill(writes: false, syncs: true)
        place(command(0x00, namespace: 1), queue: 1)
        place(io(0x01, block: 1, forceUnitAccess: true), queue: 1)
        ring(1)
        #expect(eventually { storage.syncs >= 3 })
        #expect(entry(1, at: 0) == nil)
        #expect(stalls.paths.withLock { $0 } == [storage.path], "one pause for the disk")
        storage.fill(writes: false, syncs: false)
        #expect(nextStatus(1) == 0)
        #expect(nextStatus(1) == 0)
        #expect(eventually { stalls.recoveries.withLock { $0 } == 1 })
    }

    @Test func continuesAShortWrite() {
        enable()
        createQueues(1)
        let data = pattern(1024)
        memory.write(Data(data), at: Self.buffer)
        storage.stopNextWrite(after: 512)
        #expect(run(io(0x01, block: 4, count: 2), queue: 1) == 0)
        #expect(
            Array(storage.operations.prefix(2)) == [
                .write(offset: 2048, count: 1024), .write(offset: 2560, count: 512),
            ])
        #expect(storage.contents(at: 2048, count: 1024) == data)
        #expect(eventually { stalls.recoveries.withLock { $0 } == 1 })
    }

    // A held write copies what is left of it from the command's guest memory each time it is tried.
    @Test func retriesAHeldWriteFromGuestMemory() {
        enable()
        createQueues(1)
        storage.fill(writes: true, syncs: true)
        memory.write(Data(pattern(4096)), at: Self.buffer)
        place(io(0x01, block: 4, count: 8), queue: 1)
        ring(1)
        #expect(eventually { stalls.paths.withLock { $0 } == [storage.path] })
        #expect(eventually { storage.operations.count >= 3 }, "tried again")
        storage.fill(writes: false, syncs: false)
        #expect(nextStatus(1) == 0)
        #expect(storage.contents(at: 2048, count: 4096) == pattern(4096))
        #expect(storage.operations.allSatisfy { $0 == .write(offset: 2048, count: 4096) })
    }

    // MARK: - Snapshots

    @Test func quiescesForASnapshot() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(io(0x01, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .write(offset: 512, count: 512) })
        let result = Mutex<SyncResult?>(nil)
        let controller = controller
        Thread {
            let answer = controller.quiesce()
            result.withLock { $0 = answer }
        }.start()
        settle()
        #expect(result.withLock { $0 } == nil, "the quiesce waits for the write")
        storage.open(offset: 512)
        #expect(eventually { result.withLock { $0 } == .done })
        #expect(storage.operations == [.write(offset: 512, count: 512), .sync])
        #expect(nextStatus(1) == 0)

        place(io(0x02, block: 1), queue: 1)
        ring(1)
        settle()
        #expect(storage.operations.count == 2, "nothing taken while quiet")
        controller.resume()
        #expect(nextStatus(1) == 0)
    }

    @Test func reportsAFullDiskWhileQuiescing() {
        enable()
        createQueues(1)
        storage.fill(writes: true, syncs: true)
        storage.hold(offset: 512)
        place(io(0x01, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .write(offset: 512, count: 512) })
        let result = Mutex<SyncResult?>(nil)
        let controller = controller
        Thread {
            let answer = controller.quiesce()
            result.withLock { $0 = answer }
        }.start()
        storage.open(offset: 512)
        #expect(eventually { result.withLock { $0 } == .full })
        // The machine hears of it from a queue of its own, maybe after the quiesce answered.
        #expect(eventually { stalls.paths.withLock { $0 } == [storage.path] })
        #expect(entry(1, at: 0) == nil, "the write stays held")
        controller.resume()
        storage.fill(writes: false, syncs: false)
        #expect(nextStatus(1) == 0)
    }

    // The quiesce begins while the held write is out for a retry that finds no room either.
    @Test func reportsAFullDiskToAQuiesceThatBeganDuringARetry() {
        enable()
        createQueues(1)
        storage.fill(writes: true, syncs: true)
        place(io(0x01, block: 1), queue: 1)
        ring(1)
        #expect(eventually { stalls.paths.withLock { $0 } == [storage.path] })
        storage.hold(offset: 512)
        #expect(storage.waitForGate { $0 == .write(offset: 512, count: 512) })
        let result = Mutex<SyncResult?>(nil)
        let controller = controller
        Thread {
            let answer = controller.quiesce()
            result.withLock { $0 = answer }
        }.start()
        settle()
        #expect(result.withLock { $0 } == nil, "the quiesce waits for the write being retried")
        storage.open(offset: 512)
        #expect(eventually { result.withLock { $0 } == .full })
        controller.resume()
        storage.fill(writes: false, syncs: false)
        #expect(nextStatus(1) == 0)
    }

    // A snapshot's files never move under a write, also one a reset left running.
    @Test func quiescesOnlyOnceAnAbandonedWriteEnds() {
        abandonAWrite()
        let result = Mutex<SyncResult?>(nil)
        let controller = controller
        Thread {
            let answer = controller.quiesce()
            result.withLock { $0 = answer }
        }.start()
        settle()
        #expect(result.withLock { $0 } == nil, "the quiesce waits for the abandoned write")
        storage.open(offset: 512)
        #expect(eventually { result.withLock { $0 } == .done })
        #expect(storage.operations == [.write(offset: 512, count: 512), .sync])
        controller.resume()
    }

    @Test func readsWhileWritesFillTheirShare() {
        enable()
        createQueues(1, submissionSize: 32, completionSize: 32)
        let share = NVMeController.threads / 2
        for block in 1...share {
            storage.hold(offset: UInt64(block) * 512)
            place(io(0x01, block: UInt64(block)), queue: 1)
        }
        ring(1)
        #expect(storage.waitForGate({ if case .write = $0 { true } else { false } }, count: share))
        let past = UInt64(share + 1) * 512
        place(io(0x01, block: UInt64(share + 1)), queue: 1)
        let reading = io(0x02, block: 100, prp1: Self.buffer + 0x1000)
        place(reading, queue: 1)
        ring(1)
        let first = next(1)
        #expect(first?.identifier == UInt16(reading[0] >> 16) && first?.status == 0, "the read went first")
        settle()
        #expect(!storage.operations.contains(.write(offset: past, count: 512)), "past the share")
        storage.open(offset: 512)
        #expect(eventually { storage.operations.contains(.write(offset: past, count: 512)) })
    }

    // MARK: - Stop

    // What waits for room is dropped, and nothing reaches the image, the queues or the interrupt controller after.
    @Test func closesWhileAWriteIsHeld() {
        useVector(1)
        enable()
        createQueues(1)
        storage.fill(writes: true, syncs: true)
        place(io(0x01, block: 1), queue: 1)
        ring(1)
        #expect(eventually { stalls.paths.withLock { $0 } == [storage.path] })
        #expect(closeOnAThread().wait(timeout: .now() + 5) == .success)
        let operations = storage.operations.count
        let sent = signals.messages.count
        storage.fill(writes: false, syncs: false)
        settle()
        #expect(storage.operations.count == operations, "no retry after the close")
        #expect(entry(1, at: 0) == nil)
        #expect(signals.messages.count == sent)
        #expect(stalls.recoveries.withLock { $0 } == 0)
    }

    @Test func dropsAParkedCommandOnClose() {
        abandonAWrite()
        place(io(0x02, block: 1, prp1: Self.buffer + 0x1000), queue: 1)
        ring(1)
        settle()
        let closing = closeOnAThread()
        settle()
        storage.open(offset: 512)
        #expect(closing.wait(timeout: .now() + 5) == .success)
        settle()
        #expect(storage.operations == [.write(offset: 512, count: 512)], "the parked read never reaches the image")
        #expect(entry(1, at: 0) == nil)
    }

    @Test func closesOnceTheTransferInFlightEnds() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .read(offset: 512, count: 512) })
        let closing = closeOnAThread()
        settle()
        #expect(closing.wait(timeout: .now()) == .timedOut, "the close waits for the read")
        storage.open(offset: 512)
        #expect(closing.wait(timeout: .now() + 5) == .success)
        settle()
        #expect(entry(1, at: 0) == nil)
    }

    // MARK: - Deallocation and Write Zeroes (ADR-0075)

    // Dataset Management's range list: each range a starting block and a count of blocks.
    static func rangeList(_ ranges: [(block: UInt64, count: UInt32)]) -> Data {
        var data = Data()
        for range in ranges {
            withUnsafeBytes(of: UInt32(0)) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: range.count.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: range.block.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    // Dataset Management of `count` ranges, a list the caller wrote, at PRP1 and PRP2.
    func datasetManagement(
        count: Int, prp1: UInt64 = lists, prp2: UInt64 = 0, deallocates: Bool = true, hints: UInt32 = 0,
        namespace: UInt32 = 1
    ) -> [UInt32] {
        command(
            0x09, namespace: namespace, prp1: prp1, prp2: prp2, [UInt32(count - 1), (deallocates ? 1 << 2 : 0) | hints])
    }

    // Dataset Management with Deallocate of the ranges, its list at `lists`.
    func deallocation(_ ranges: [(block: UInt64, count: UInt32)], namespace: UInt32 = 1) -> [UInt32] {
        memory.write(Self.rangeList(ranges), at: Self.lists)
        return datasetManagement(count: ranges.count, namespace: namespace)
    }

    func writeZeroes(
        block: UInt64, count: Int, deallocates: Bool = false, forceUnitAccess: Bool = false, namespace: UInt32 = 1
    ) -> [UInt32] {
        command(
            0x08, namespace: namespace,
            [
                UInt32(truncatingIfNeeded: block), UInt32(truncatingIfNeeded: block >> 32),
                UInt32(count - 1) | (deallocates ? 1 << 25 : 0) | (forceUnitAccess ? 1 << 30 : 0),
            ])
    }

    struct DeallocationIdentity {
        // ONCS of the controller.
        var commands: UInt16
        // NSFEAT, DLFEAT, NSZE, NCAP and NUSE, and bytes 64 to 73 of the namespace.
        var features: UInt8
        var deallocation: UInt8
        var sizes: [UInt64]
        var hints: [UInt8]
    }

    func identifyDeallocation() -> DeallocationIdentity {
        #expect(admin(command(0x06, prp1: Self.buffer, [1])) == 0)
        let identity = bytes(at: Self.buffer, count: 4096)
        #expect(admin(command(0x06, namespace: 1, prp1: Self.buffer, [0])) == 0)
        let namespace = bytes(at: Self.buffer, count: 4096)
        return DeallocationIdentity(
            commands: UInt16(identity[520]) | UInt16(identity[521]) << 8, features: namespace[24],
            deallocation: namespace[33],
            sizes: (0..<3).map { index in
                namespace[index * 8..<index * 8 + 8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            },
            hints: Array(namespace[64..<74]))
    }

    // A controller over `other` in place of the test's.
    func use(_ other: ScriptedBlockStorage) {
        controller.close()
        controller = Self.makeController(memory: memory, storage: other, signals: signals, stalls: stalls)
    }

    @Test func identifiesDeallocationAndWriteZeroes() {
        enable()
        let identity = identifyDeallocation()
        #expect(identity.commands == 0x000C, "Write Zeroes and Dataset Management")
        #expect(identity.features == 0, "not thin provisioned, no granularity")
        #expect(identity.deallocation == 0x09, "deallocated blocks read as zeros, and Write Zeroes takes DEAC")
        #expect(identity.sizes == [2048, 2048, 2048], "NUSE is NSZE")
        #expect(identity.hints.allSatisfy { $0 == 0 }, "no write or deallocation granularity")
    }

    @Test func offersNoDeallocationOnAVolumeWithoutHoles() {
        let other = ScriptedBlockStorage(deallocationBlock: nil)
        other.store(pattern(4096), at: 0)
        use(other)
        enable()
        createQueues(1)
        let identity = identifyDeallocation()
        #expect(identity.commands == 0x0008, "Write Zeroes alone")
        #expect(identity.features == 0)
        #expect(identity.deallocation == 0x01, "unwritten blocks read as zeros, and Write Zeroes always writes")
        #expect(run(deallocation([(8, 8)]), queue: 1) == 0x01)
        #expect(run(writeZeroes(block: 0, count: 8, deallocates: true), queue: 1) == 0)
        #expect(other.operations == [.write(offset: 0, count: 4096)])
        #expect(other.contents(at: 0, count: 4096) == [UInt8](repeating: 0, count: 4096))
    }

    @Test func deallocatesWholeBlocksOfTheVolume() {
        let data = pattern(16384)
        storage.store(data, at: 0)
        enable()
        createQueues(1)
        #expect(run(deallocation([(1, 15)]), queue: 1) == 0)
        #expect(storage.operations == [.deallocate(offset: 4096, count: 4096)])
        #expect(run(deallocation([(8, 8)]), queue: 1) == 0)
        #expect(storage.operations.last == .deallocate(offset: 4096, count: 4096))
        #expect(run(deallocation([(1, 6)]), queue: 1) == 0)
        #expect(storage.operations.count == 2, "no whole block")
        #expect(storage.contents(at: 512, count: 3584) == Array(data[512..<4096]), "a part of a block keeps its data")
        #expect(storage.contents(at: 4096, count: 4096) == [UInt8](repeating: 0, count: 4096))
        #expect(storage.contents(at: 8192, count: 8192) == Array(data[8192...]))
    }

    @Test func mergesRangesBeforeRounding() {
        enable()
        createQueues(1)
        #expect(run(deallocation([(7, 9), (0, 7)]), queue: 1) == 0)
        #expect(storage.operations == [.deallocate(offset: 0, count: 8192)])
    }

    // The list's ranges in a namespace of 2048 blocks on a volume of 4 KiB blocks.
    func parse(_ ranges: [(block: UInt64, count: UInt32)]) throws -> [Range<UInt64>] {
        try Self.rangeList(ranges).withUnsafeBytes {
            NVMeController.deallocation(list: $0, blocks: 2048, block: 4096)
        }.get()
    }

    @Test func joinsRangesInsideOthersAndSkipsEmptyOnes() throws {
        #expect(try parse([(0, 16), (2, 2)]) == [0..<8192], "a range inside another")
        #expect(try parse([(8, 8), (8, 8)]) == [4096..<8192], "the same range twice")
        #expect(try parse([(.max, 0), (8, 8)]) == [4096..<8192], "an empty range is not checked")
        #expect(try parse([(0, 0)]).isEmpty)
    }

    // A punch past the end of the image keeps its size, so the namespace's last block is freed too.
    @Test func deallocatesTheTailOfTheNamespace() {
        let other = ScriptedBlockStorage(size: (1 << 20) + 512)
        use(other)
        enable()
        createQueues(1)
        #expect(run(deallocation([(2044, 5)]), queue: 1) == 0)
        #expect(other.operations == [.deallocate(offset: 1 << 20, count: 4096)])
    }

    // NR is 255 and the list starts half way into a page, so PRP2 holds its second half.
    @Test func readsUpTo256RangesAcrossPages() {
        enable()
        createQueues(1)
        let ranges = (0..<255).map { (block: UInt64($0) * 8 + 1, count: UInt32(1)) } + [(block: 2040, count: 8)]
        let list = Self.rangeList(ranges)
        let first = Self.lists + 2048
        let second = Self.lists + 0x2000
        memory.write(list.prefix(2048), at: first)
        memory.write(list.suffix(2048), at: second)
        #expect(run(datasetManagement(count: 256, prp1: first, prp2: second), queue: 1) == 0)
        #expect(storage.operations == [.deallocate(offset: 2040 * 512, count: 4096)])
    }

    @Test func refusesRangesOutsideTheNamespace() {
        enable()
        createQueues(1)
        #expect(run(deallocation([(.max, 2)]), queue: 1) == 0x80, "a range that overflows")
        #expect(run(deallocation([(2048, 1)]), queue: 1) == 0x80)
        #expect(run(deallocation([(0, 8), (2047, 2)]), queue: 1) == 0x80, "one range out stops them all")
        #expect(storage.operations.isEmpty)
    }

    // IDR, IDW and the context attributes are hints, which the controller may ignore.
    @Test func ignoresDatasetManagementWithoutDeallocate() {
        enable()
        createQueues(1)
        let outside = Self.base + UInt64(Self.memorySize)
        #expect(run(datasetManagement(count: 1, prp1: outside, deallocates: false, hints: 0b11), queue: 1) == 0)
        #expect(storage.operations.isEmpty)
    }

    @Test func refusesARangeListOutsideMemory() {
        enable()
        createQueues(1)
        #expect(run(datasetManagement(count: 1, prp1: Self.base + UInt64(Self.memorySize)), queue: 1) == 0x04)
        #expect(storage.operations.isEmpty)
    }

    @Test func refusesOtherNamespaces() {
        enable()
        createQueues(1)
        #expect(run(deallocation([(0, 8)], namespace: 2), queue: 1) == 0x0B)
        #expect(run(writeZeroes(block: 0, count: 8, namespace: 2), queue: 1) == 0x0B)
        #expect(storage.operations.isEmpty)
    }

    // Blocks Dataset Management does not deallocate keep their data (NVM Command Set 1.1, 3.3.3).
    @Test func leavesRangesTheVolumeCannotPunch() {
        let data = pattern(65536)
        storage.store(data, at: 0)
        enable()
        createQueues(1)
        for error in [ENOTSUP, EINVAL, ENOSPC] {
            storage.failNext("deallocate", with: error)
        }
        #expect(run(deallocation([(0, 8), (16, 8), (32, 8), (48, 8)]), queue: 1) == 0)
        #expect(storage.operations.count == 4)
        #expect(storage.contents(at: 0, count: 24576) == Array(data[..<24576]))
        #expect(storage.contents(at: 24576, count: 4096) == [UInt8](repeating: 0, count: 4096))
        #expect(stalls.paths.withLock { $0 }.isEmpty, "the machine goes on")
        #expect(identifyDeallocation().commands == 0x000C)
    }

    @Test func reportsAFailedDeallocation() {
        enable()
        createQueues(1)
        storage.failNext("deallocate", with: EIO)
        #expect(run(deallocation([(0, 8), (16, 8)]), queue: 1) == 0x06)
        #expect(storage.operations == [.deallocate(offset: 0, count: 4096)], "the second is not punched")
    }

    @Test func synchronizesDeallocationWithTheCacheOff() {
        enable()
        createQueues(1)
        #expect(admin(command(0x09, [0x06, 0])) == 0)
        storage.holdSyncs(true)
        place(deallocation([(0, 8)]), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .sync })
        #expect(entry(1, at: 0) == nil, "the command waits for the sync")
        storage.holdSyncs(false)
        #expect(nextStatus(1) == 0)
        #expect(storage.operations == [.deallocate(offset: 0, count: 4096), .sync])

        storage.fill(writes: false, syncs: true)
        place(deallocation([(8, 8)]), queue: 1)
        ring(1)
        #expect(eventually { stalls.paths.withLock { $0 } == [storage.path] })
        #expect(entry(1, at: 1) == nil, "held while the volume is full")
        storage.fill(writes: false, syncs: false)
        #expect(nextStatus(1) == 0)
        #expect(eventually { stalls.recoveries.withLock { $0 } == 1 })
    }

    @Test func zeroesThroughAHoleWithDeallocate() {
        let data = pattern(16384)
        storage.store(data, at: 0)
        enable()
        createQueues(1)
        #expect(run(writeZeroes(block: 1, count: 24, deallocates: true), queue: 1) == 0)
        #expect(
            storage.operations == [
                .deallocate(offset: 4096, count: 8192), .write(offset: 512, count: 3584),
                .write(offset: 12288, count: 512),
            ])
        #expect(storage.contents(at: 512, count: 12288) == [UInt8](repeating: 0, count: 12288))
        #expect(storage.contents(at: 0, count: 512) == Array(data[..<512]))
        #expect(storage.contents(at: 12800, count: 3584) == Array(data[12800...]))
    }

    // The host asked to keep the blocks, as Linux's BLKZEROOUT does.
    @Test func zeroesByWritingWithoutDeallocate() {
        storage.store(pattern(16384), at: 0)
        enable()
        createQueues(1)
        #expect(run(writeZeroes(block: 1, count: 24), queue: 1) == 0)
        #expect(storage.operations == [.write(offset: 512, count: 12288)])
        #expect(storage.contents(at: 512, count: 12288) == [UInt8](repeating: 0, count: 12288))
    }

    @Test func zeroesByWritingWhenThePunchFails() {
        enable()
        createQueues(1)
        for error in [EIO, ENOTTY, ENOSPC] {
            storage.store(pattern(16384), at: 0)
            let before = storage.operations.count
            storage.failNext("deallocate", with: error)
            #expect(run(writeZeroes(block: 1, count: 24, deallocates: true), queue: 1) == 0, "\(error)")
            #expect(
                Array(storage.operations.dropFirst(before)) == [
                    .deallocate(offset: 4096, count: 8192), .write(offset: 512, count: 12288),
                ], "\(error)")
            #expect(storage.contents(at: 512, count: 12288) == [UInt8](repeating: 0, count: 12288), "\(error)")
        }
    }

    // No data moves, so MDTS, 128 KiB, does not bound it.
    @Test func zeroesPastTheTransferLimit() {
        let other = ScriptedBlockStorage(size: 32 << 20)
        other.store([UInt8](repeating: 0xAB, count: 32 << 20), at: 0)
        use(other)
        enable()
        createQueues(1)
        #expect(run(writeZeroes(block: 0, count: 0x1_0000), queue: 1) == 0)
        #expect(
            other.operations
                == (0..<32).map { ScriptedBlockStorage.Operation.write(offset: UInt64($0) << 20, count: 1 << 20) })
        #expect(other.contents(at: 0, count: 32 << 20).allSatisfy { $0 == 0 })
    }

    @Test func refusesWriteZeroesOutsideTheNamespaceOrOnAReadOnlyDisk() {
        enable()
        createQueues(1)
        #expect(run(writeZeroes(block: 0xFFFF_FFFF_FFFF_FFF0, count: 32), queue: 1) == 0x80)
        #expect(run(writeZeroes(block: 2047, count: 2), queue: 1) == 0x80)
        #expect(storage.operations.isEmpty)
        use(ScriptedBlockStorage(readOnly: true))
        startOver()
        createQueues(1)
        #expect(run(writeZeroes(block: 0, count: 8), queue: 1) == 0x280)
    }

    // Write Zeroes' writes wait for room as any write does.
    @Test func holdsWriteZeroesWhileTheVolumeIsFull() {
        storage.store(pattern(16384), at: 0)
        enable()
        createQueues(1)
        storage.fill(writes: true, syncs: false)
        place(writeZeroes(block: 1, count: 24, deallocates: true), queue: 1)
        ring(1)
        #expect(eventually { stalls.paths.withLock { $0 } == [storage.path] })
        #expect(eventually { storage.operations.count >= 4 }, "tried again")
        #expect(entry(1, at: 0) == nil)
        storage.fill(writes: false, syncs: false)
        #expect(nextStatus(1) == 0)
        #expect(storage.contents(at: 512, count: 12288) == [UInt8](repeating: 0, count: 12288))
        #expect(eventually { stalls.recoveries.withLock { $0 } == 1 })
    }

    @Test func synchronizesWriteZeroesWithFUA() {
        enable()
        createQueues(1)
        #expect(run(writeZeroes(block: 1, count: 24, deallocates: true, forceUnitAccess: true), queue: 1) == 0)
        #expect(
            storage.operations == [
                .deallocate(offset: 4096, count: 8192), .write(offset: 512, count: 3584),
                .write(offset: 12288, count: 512), .sync,
            ])
    }

    // With nothing left to write, the sync comes after the punch.
    @Test func synchronizesAnAlignedWriteZeroesWithFUA() {
        enable()
        createQueues(1)
        #expect(run(writeZeroes(block: 8, count: 16, deallocates: true, forceUnitAccess: true), queue: 1) == 0)
        #expect(storage.operations == [.deallocate(offset: 4096, count: 8192), .sync])
        #expect(admin(command(0x09, [0x06, 0])) == 0)
        #expect(run(writeZeroes(block: 8, count: 16, deallocates: true), queue: 1) == 0)
        #expect(storage.operations.suffix(2) == [.deallocate(offset: 4096, count: 8192), .sync], "the cache off")
    }

    @Test func quiesceWaitsForADeallocation() {
        enable()
        createQueues(1)
        storage.hold(offset: 4096)
        place(deallocation([(8, 8)]), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .deallocate(offset: 4096, count: 4096) })
        let result = Mutex<SyncResult?>(nil)
        let controller = controller
        Thread {
            let answer = controller.quiesce()
            result.withLock { $0 = answer }
        }.start()
        settle()
        #expect(result.withLock { $0 } == nil, "the quiesce waits for the punch")
        storage.open(offset: 4096)
        #expect(eventually { result.withLock { $0 } == .done })
        #expect(nextStatus(1) == 0)
        controller.resume()
    }

    // ADR-0052 point 4: a punch a reset left running is a write, which later commands on its blocks wait for.
    @Test func ordersALaterWriteAfterAnAbandonedDeallocation() {
        enable()
        createQueues(1)
        storage.hold(offset: 4096)
        place(deallocation([(8, 8)]), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .deallocate(offset: 4096, count: 4096) })
        resetAndEnable()
        createQueues(1)
        memory.write(Data(repeating: 0xBB, count: 512), at: Self.buffer)
        place(io(0x01, block: 8), queue: 1)
        ring(1)
        settle()
        #expect(storage.operations == [.deallocate(offset: 4096, count: 4096)], "the write waits off the host")
        storage.open(offset: 4096)
        #expect(nextStatus(1) == 0, "only the write completes")
        #expect(storage.contents(at: 4096, count: 512) == [UInt8](repeating: 0xBB, count: 512))
        settle()
        #expect(entry(1, at: 1) == nil)
    }

    // Write Zeroes' pieces after the one a reset left running never start.
    @Test func dropsTheRestOfWriteZeroesAfterAReset() {
        enable()
        createQueues(1)
        storage.hold(offset: 512)
        place(writeZeroes(block: 1, count: 24, deallocates: true), queue: 1)
        ring(1)
        #expect(storage.waitForGate { $0 == .write(offset: 512, count: 3584) })
        resetAndEnable()
        letTheHostReturn()
        #expect(storage.operations == [.deallocate(offset: 4096, count: 8192), .write(offset: 512, count: 3584)])
        #expect(entry(1, at: 0) == nil)
    }

    // A deallocation that waited behind a write a reset left running is dropped with the next reset.
    @Test func dropsADeallocationAfterAReset() {
        abandonAWrite()
        place(deallocation([(0, 8)]), queue: 1)
        ring(1)
        settle()
        resetAndEnable()
        letTheHostReturn()
        #expect(storage.operations == [.write(offset: 512, count: 512)], "the deallocation never reaches the image")
        #expect(entry(0, at: 0) == nil && entry(1, at: 0) == nil)
    }

    // MARK: - Saved state (ADR-0064)

    // A controller of a new machine, over the same memory and disk, takes the saved one's place.
    func restoreIntoANewController() throws {
        #expect(controller.quiesce() == .done)
        let saved = controller.capture()
        controller.close()
        storage.openEverything()
        controller = Self.makeController(memory: memory, storage: storage, signals: signals, stalls: stalls)
        try controller.restore(saved)
    }

    @Test func restoresQueuesAndOutstandingEventRequests() throws {
        enable()
        createQueues(1)
        place(command(0x0C))
        place(command(0x0C))
        ring()
        settle()
        // A read the driver rang while the machine was saved: the restored controller takes it once it resumes.
        memory.write(Data(count: 512), at: Self.buffer)
        place(io(0x02, block: 1), queue: 1)
        try restoreIntoANewController()
        ring(1)
        settle()
        #expect(entry(1, at: 0) == nil, "nothing taken before the machine resumes")
        controller.resume()
        #expect(status & 1 == 1, "ready")
        #expect(nextStatus(1) == 0)
        #expect(bytes(at: Self.buffer, count: 5) == Array("BLOCK".utf8))
        // Two requests wait as they did: two more reach AERL's four, and a fifth completes as one too many.
        for _ in 0..<3 {
            place(command(0x0C))
        }
        ring()
        #expect(nextStatus() == 0x105)
        #expect(entry(0, at: 3) == nil, "the others wait for an event")
    }

    @Test func keepsTheCompletionQueuesPhaseAndHead() throws {
        enable()
        createQueues(1, submissionSize: 4, completionSize: 4)
        for _ in 0..<3 {
            #expect(run(io(0x02, block: 1), queue: 1) == 0)
        }
        try restoreIntoANewController()
        controller.resume()
        // The fourth entry goes where the ring wraps, and the fifth with the next pass's phase.
        #expect(run(io(0x02, block: 1), queue: 1) == 0)
        #expect(run(io(0x02, block: 1), queue: 1) == 0)
    }

    // Completions that wait for room on a full queue reach the driver once it frees some, with their phase.
    @Test func keepsTheCompletionsThatWaitForRoom() throws {
        enable()
        createQueues(1, submissionSize: 8, completionSize: 4)
        for block in 1...5 {
            place(io(0x02, block: UInt64(block)), queue: 1)
        }
        ring(1)
        #expect(storage.waitForOperations(5))
        settle()
        #expect(entry(1, at: 2) != nil && entry(1, at: 3) == nil, "three entries fill the queue")
        try restoreIntoANewController()
        #expect(Self.nvmeState(controller.capture())?.completionQueues.first { $0.id == 1 }?.held.count == 2)
        controller.resume()
        var identifiers: Set<UInt16> = []
        for _ in 0..<5 {
            let completion = try #require(next(1))
            #expect(completion.status == 0)
            identifiers.insert(completion.identifier)
        }
        #expect(identifiers.count == 5)
        settle()
        #expect(entry(1, at: 1, pass: 1) == nil, "no sixth")
    }

    @Test func quiescesBeforeSaving() {
        enable()
        createQueues(1)
        #expect(controller.quiesce() == .done)
        place(io(0x02, block: 1), queue: 1)
        ring(1)
        settle()
        #expect(entry(1, at: 0) == nil, "nothing taken while quiesced")
        controller.resume()
        #expect(nextStatus(1) == 0)
    }

    @Test func refusesAQueueOutsideMemory() throws {
        enable()
        createQueues(1)
        #expect(controller.quiesce() == .done)
        guard case .nvme(var saved) = controller.capture() else {
            Issue.record("not an NVMe controller's state")
            return
        }
        saved.submissionQueues[1].base = Self.base + UInt64(Self.memorySize)
        #expect(throws: HypervisorError.self) { try controller.restore(.nvme(saved)) }
        saved = try #require(Self.nvmeState(controller.capture()))
        saved.blocks += 1
        #expect(throws: HypervisorError.self) { try controller.restore(.nvme(saved)) }
        controller.resume()
    }

    // A restore onto a volume without holes keeps what Identify told the driver, and the blocks keep their data.
    @Test func keepsDeallocationOfferedAcrossARestore() throws {
        enable()
        createQueues(1)
        #expect(controller.quiesce() == .done)
        let saved = controller.capture()
        #expect(Self.nvmeState(saved)?.offersDeallocation == true)
        let other = ScriptedBlockStorage(deallocationBlock: nil)
        other.store(pattern(8192), at: 0)
        use(other)
        try controller.restore(saved)
        controller.resume()
        let identity = identifyDeallocation()
        #expect(identity.commands == 0x000C && identity.deallocation == 0x09)
        #expect(run(deallocation([(0, 16)]), queue: 1) == 0)
        #expect(other.operations.isEmpty)
        #expect(other.contents(at: 0, count: 8192) == pattern(8192))
        #expect(run(writeZeroes(block: 0, count: 16, deallocates: true), queue: 1) == 0)
        #expect(other.operations == [.write(offset: 0, count: 8192)])
    }

    @Test func offersNoDeallocationAfterARestoreOfAControllerThatDidNot() throws {
        use(ScriptedBlockStorage(deallocationBlock: nil))
        enable()
        createQueues(1)
        #expect(controller.quiesce() == .done)
        let saved = controller.capture()
        let other = ScriptedBlockStorage()
        use(other)
        try controller.restore(saved)
        controller.resume()
        let identity = identifyDeallocation()
        #expect(identity.commands == 0x0008 && identity.deallocation == 0x01)
        #expect(run(deallocation([(0, 8)]), queue: 1) == 0x01)
        #expect(other.operations.isEmpty)
    }

    static func nvmeState(_ state: DeviceState) -> NVMeController.SavedState? {
        guard case .nvme(let saved) = state else { return nil }
        return saved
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

    // A request at the start of RAM, as EDK2's QemuFwCfgLib places one, and its status once the device took it.
    @discardableResult
    func dma(_ device: FirmwareConfiguration, control: UInt32, length: UInt32, target: UInt64) -> UInt32 {
        var request = Data()
        for field in [control, length, UInt32(target >> 32), UInt32(target & 0xFFFF_FFFF)] {
            request.append(contentsOf: field.bigEndianBytes)
        }
        memory.write(request, at: 0x4000_0000)
        device.write(UInt64(0x4000_0000).byteSwapped, at: 0x10, width: 8)
        return memory.read(0x4000_0000, count: 4).map(UInt32.init(bigEndianBytes:)) ?? .max
    }

    func offset(_ device: FirmwareConfiguration) -> Int? {
        guard case .firmwareConfiguration(let saved) = device.capture() else { return nil }
        return saved.offset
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

    // As QEMU's `-boot menu=on,splash-time=0`, which ArmVirtQemu turns into a front page timeout of 0.
    @Test func theBootManagerWaitsNoTime() {
        let device = FirmwareConfiguration(
            base: 0x0902_0000, memory: memory, items: BootManagerWait.items,
            files: [.init(name: "etc/ramfb", data: Data(count: 28))] + BootManagerWait.files)
        select(device, BootManagerWait.menuItem)
        #expect(device.read(at: 0, width: 2) == 1)
        select(device, 0x0019)
        let directory = (0..<(4 + 2 * 64)).map { _ in UInt8(device.read(at: 0, width: 1)) }
        let entry = directory[(4 + 64)...]
        #expect(Array(entry.prefix(4)) == [0, 0, 0, 2], "two bytes")
        #expect(Array(entry.dropFirst(4).prefix(2)) == [0x00, 0x21])
        #expect(String(decoding: entry.dropFirst(8).prefix { $0 != 0 }, as: UTF8.self) == "etc/boot-menu-wait")
        select(device, 0x0021)
        #expect(device.read(at: 0, width: 2) == 0)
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

    // As QEMU's fw_cfg_dma_transfer: what is left of the item, then zeros in guest memory, and the offset at the item's
    // end, not the length's; a range that leaves RAM fails and writes nothing.
    @Test func aReadPastAnItemZeroFillsInGuestMemory() {
        let file = Data((1...16).map { UInt8($0) })
        let device = FirmwareConfiguration(
            base: 0x0902_0000, memory: memory, files: [.init(name: "etc/sixteen", data: file)])
        memory.write(Data(repeating: 0xEE, count: 0x8000), at: 0x4000_1000)
        #expect(dma(device, control: 0x0020_0000 | 0x08 | 0x02, length: 0x8000, target: 0x4000_1000) == 0)
        #expect(memory.read(0x4000_1000, count: 16) == file)
        #expect(memory.read(0x4000_1010, count: 0x8000 - 16) == Data(count: 0x8000 - 16))
        #expect(offset(device) == 16)
        #expect(device.read(at: 0, width: 4) == 0, "nothing more of the item")

        memory.write(Data(repeating: 0xEE, count: 16), at: 0x4000_FFF0)
        #expect(dma(device, control: 0x0020_0000 | 0x08 | 0x02, length: 32, target: 0x4000_FFF0) == 1)
        #expect(memory.read(0x4000_FFF0, count: 16) == Data(repeating: 0xEE, count: 16))
    }

    // A write goes only into a writable item that holds all of it, else it fails before guest memory is read; the
    // offset moves by what the item had, as QEMU's does.
    @Test func aWriteThatDoesNotFitChangesNothing() {
        let writes = Mutex<[Data]>([])
        let device = FirmwareConfiguration(
            base: 0x0902_0000, memory: memory,
            files: [
                .init(name: "etc/written", data: Data(count: 16)) { data in writes.withLock { $0.append(data) } },
                .init(name: "etc/read-only", data: Data(count: 16)),
            ])
        memory.write(Data(repeating: 0x5A, count: 64), at: 0x4000_2000)
        #expect(dma(device, control: 0x0020_0000 | 0x08 | 0x10, length: 64, target: 0x4000_2000) == 1)
        #expect(writes.withLock { $0 }.isEmpty)
        #expect(offset(device) == 16)
        guard case .firmwareConfiguration(let saved) = device.capture() else { return }
        #expect(saved.written.isEmpty, "the file is as it was")
        #expect(dma(device, control: 0x0021_0000 | 0x08 | 0x10, length: 16, target: 0x4000_2000) == 1)

        #expect(dma(device, control: 0x0020_0000 | 0x08 | 0x10, length: 16, target: 0x4000_2000) == 0)
        #expect(writes.withLock { $0 } == [Data(repeating: 0x5A, count: 16)])
    }

    // The data register gives zeros past an item and leaves the offset at its end, which is as far as a restore takes.
    @Test func theDataRegisterStopsAtTheEndOfItsItem() throws {
        let device = FirmwareConfiguration(base: 0x0902_0000, memory: memory, files: [])
        select(device, 0x0000)
        #expect(device.read(at: 0, width: 8) == UInt64(UInt32(littleEndian: 0x554D_4551)))
        #expect(device.read(at: 0, width: 8) == 0)
        #expect(offset(device) == 4)
        guard case .firmwareConfiguration(var saved) = device.capture() else { return }
        saved.offset = 5
        #expect(throws: HypervisorError.self) { try device.restore(.firmwareConfiguration(saved)) }
    }

    // A skip, the data register and DMA each go on where the last left the item, and a write lands at that offset.
    @Test func transfersGoOnFromTheOffset() {
        let file = Data((1...16).map { UInt8($0) })
        let writes = Mutex<[Data]>([])
        let device = FirmwareConfiguration(
            base: 0x0902_0000, memory: memory,
            files: [
                .init(name: "etc/sixteen", data: file),
                .init(name: "etc/written", data: Data(count: 8)) { data in writes.withLock { $0.append(data) } },
            ])
        memory.write(Data(repeating: 0xEE, count: 16), at: 0x4000_1000)
        #expect(dma(device, control: 0x0020_0000 | 0x08 | 0x04, length: 5, target: 0) == 0)
        #expect(dma(device, control: 0x02, length: 16, target: 0x4000_1000) == 0)
        #expect(memory.read(0x4000_1000, count: 16) == file.suffix(11) + Data(count: 5))
        #expect(offset(device) == 16)

        select(device, 0x0020)
        #expect(device.read(at: 0, width: 4) == 0x0403_0201)
        #expect(device.read(at: 0, width: 2) == 0x0605)
        #expect(dma(device, control: 0x02, length: 10, target: 0x4000_1000) == 0)
        #expect(memory.read(0x4000_1000, count: 10) == file.suffix(10))
        #expect(offset(device) == 16)

        memory.write(Data([0xA1, 0xA2, 0xA3, 0xA4]), at: 0x4000_2000)
        #expect(dma(device, control: 0x0021_0000 | 0x08 | 0x04, length: 4, target: 0) == 0)
        #expect(dma(device, control: 0x10, length: 4, target: 0x4000_2000) == 0)
        #expect(writes.withLock { $0 } == [Data([0, 0, 0, 0, 0xA1, 0xA2, 0xA3, 0xA4])])
        #expect(offset(device) == 8)
    }
}
