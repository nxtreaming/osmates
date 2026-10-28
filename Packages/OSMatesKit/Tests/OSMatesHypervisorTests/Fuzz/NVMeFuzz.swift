import Foundation
import OSMatesTesting

@testable import OSMatesHypervisor

// The NVMe controller: the PRP walk and Dataset Management's ranges alone, and the controller whole, with its registers,
// admin and I/O queues, commands and doorbells. Each input ends with close(), which waits for the controller's queues
// and threads, so a fault on them falls inside the input that caused it.
enum NVMeFuzz {
    static let prpRAM = 0x1_0000

    static let prp = FuzzTarget(
        name: "nvme-prp", maximumSize: 4096,
        words: FuzzRAM.words(size: prpRAM) + [0xFFF, 0x1000, 0x1001, UInt64(NVMeController.largestTransfer)],
        seeds: prpSeeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let ram = FuzzRAM(size: prpRAM)
        while !input.isExhausted {
            switch input.choice(3) {
            case 0:
                ram.poke(&input)
            case 1:
                let length =
                    input.flag()
                    ? Int(input.integer(UInt16.self)) % (NVMeController.largestTransfer + 1)
                    : Int(input.integer(UInt32.self) % (8 << 20))
                let (prp1, prp2) = (ram.address(&input), ram.address(&input))
                guard
                    case .success(let ranges) = NVMeController.ranges(
                        length: length, prp1: prp1, prp2: prp2, in: ram.memory)
                else { continue }
                guard ranges.count == length else { fatalError("nvme-prp: ranges that do not cover the length") }
                let start = UnsafeRawPointer(ram.memory.pointer)
                for part in ranges.parts {
                    guard let base = part.baseAddress.map(UnsafeRawPointer.init), base >= start,
                        base + part.count <= start + ram.size
                    else { fatalError("nvme-prp: a range outside RAM") }
                }
            default:
                let list = input.bytes(upTo: 256 * 16)
                let blocks = input.flag() ? UInt64(input.integer(UInt32.self)) : input.integer(UInt64.self) >> 24
                let block: UInt64? = input.flag() ? nil : 512 << UInt64(input.choice(12))
                let deallocation = list.withUnsafeBytes {
                    NVMeController.deallocation(list: $0, blocks: blocks, block: block)
                }
                guard case .success(let ranges) = deallocation, let block else { continue }
                check(ranges, blocks: blocks, block: block)
            }
        }
    }

    // Sorted, apart, in whole blocks of the volume, and inside the namespace but for its last block's rounding.
    private static func check(_ ranges: [Range<UInt64>], blocks: UInt64, block: UInt64) {
        let end = (blocks * UInt64(NVMeController.blockSize) + block - 1) / block * block
        for (index, range) in ranges.enumerated() {
            guard range.lowerBound % block == 0, range.upperBound % block == 0, !range.isEmpty,
                range.upperBound <= end
            else { fatalError("nvme-prp: a deallocation range outside the namespace or its blocks") }
            if index > 0, ranges[index - 1].upperBound >= range.lowerBound {
                fatalError("nvme-prp: deallocation ranges out of order or joined")
            }
        }
    }

    // MARK: - The controller

    static let ramSize = 0x4_0000
    static let adminSubmission: UInt64 = 0x1000
    static let adminCompletion: UInt64 = 0x2000
    static let lists: UInt64 = 0x1_8000
    static let buffer: UInt64 = 0x2_0000

    static func submissionBase(_ queue: Int) -> UInt64 {
        queue == 0 ? adminSubmission : 0x4000 + UInt64(queue) * 0x4000
    }

    static func completionBase(_ queue: Int) -> UInt64 {
        queue == 0 ? adminCompletion : 0x6000 + UInt64(queue) * 0x4000
    }

    enum Operation: Int, CaseIterable {
        case register, poke, enable, disable, command, createQueues, ring, head, wait, reset, busMaster
    }

    static let adminOpcodes: [UInt8] = [0x00, 0x01, 0x02, 0x04, 0x05, 0x06, 0x08, 0x09, 0x0A, 0x0C]
    static let ioOpcodes: [UInt8] = [0x00, 0x01, 0x02, 0x08, 0x09]
    static let registers: [UInt64] = [0x00, 0x08, 0x0C, 0x10, 0x14, 0x1C, 0x24, 0x28, 0x2C, 0x30, 0x34, 0x2000, 0x3000]

    static let commands = FuzzTarget(
        name: "nvme-commands", maximumSize: 8192,
        words: FuzzRAM.words(size: ramSize) + [FuzzRAM.base + buffer, FuzzRAM.base + lists, 0x1000, 0xFFFF],
        seeds: commandSeeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let machine = Machine(deallocates: input.flag())
        defer { machine.controller.close() }
        while !input.isExhausted {
            machine.step(&input)
        }
    }

    final class Machine {
        let ram = FuzzRAM(size: ramSize)
        let controller: NVMeController
        var placed: [Int: Int] = [:]
        var read: [Int: Int] = [:]
        var sizes: [Int: (submission: Int, completion: Int)] = [:]
        var identifier: UInt32 = 1

        init(deallocates: Bool) {
            let storage = ScriptedBlockStorage(size: 1 << 20, deallocationBlock: deallocates ? 4096 : nil)
            storage.store(Array("BLOCK".utf8), at: 512)
            controller = NVMeController(
                memory: ram.memory, storage: storage, serial: "FUZZ", namespaceUUID: UUID(), subsystemUUID: UUID(),
                interruptLine: { _ in }, sendMessage: { _, _ in }, retryInterval: .milliseconds(10))
            controller.writeConfiguration(0b110, at: 0x04, width: 2)
        }

        func address(_ offset: UInt64) -> UInt64 { FuzzRAM.base + offset }

        func write(_ offset: UInt64, _ value: UInt64, width: Int = 4) {
            controller.writeBAR(0, value, at: offset, width: width)
        }

        func step(_ input: inout FuzzInput) {
            switch Operation.allCases[input.choice(Operation.allCases.count)] {
            case .register:
                let offset =
                    input.flag()
                    ? registers[input.choice(registers.count)] : UInt64(input.integer(UInt16.self) & 0x3FFF)
                let width = input.flag() ? 8 : 4
                if input.flag() {
                    write(offset, input.integer(UInt64.self), width: width)
                } else {
                    _ = controller.readBAR(0, at: offset, width: width)
                }
            case .poke:
                ram.poke(&input)
            case .enable:
                let submission = Int(input.byte() % 64) + 1
                let completion = Int(input.byte() % 64) + 1
                placed = [:]
                read = [:]
                sizes = [0: (submission, completion)]
                ram.memory.write(Data(count: 0x2000), at: address(adminSubmission))
                write(0x24, UInt64(completion - 1) << 16 | UInt64(submission - 1))
                write(0x28, input.flag() ? address(adminSubmission) : ram.address(&input), width: 8)
                write(0x30, input.flag() ? address(adminCompletion) : ram.address(&input), width: 8)
                write(0x14, 1 | 6 << 16 | 4 << 20 | UInt64(input.byte() & 0b11) << 14)
            case .disable:
                write(0x14, UInt64(input.byte() & 0b11) << 14)
            case .command:
                command(&input)
            case .createQueues:
                createQueues(&input)
            case .ring:
                let queue = input.choice(5)
                let size = sizes[queue]?.submission ?? 16
                write(
                    0x1000 + UInt64(queue * 8),
                    input.flag() ? UInt64(placed[queue, default: 0] % size) : UInt64(input.integer(UInt16.self)))
            case .head:
                let queue = input.choice(5)
                let size = sizes[queue]?.completion ?? 16
                write(
                    0x1000 + UInt64(queue * 8 + 4),
                    input.flag() ? UInt64(read[queue, default: 0] % size) : UInt64(input.integer(UInt16.self)))
            case .wait:
                _ = wait(
                    queue: input.choice(5),
                    for: [.milliseconds(1), .milliseconds(10), .milliseconds(100)][input.choice(3)])
            case .reset:
                controller.resetDevice()
            case .busMaster:
                controller.writeConfiguration(input.flag() ? 0b110 : 0b010, at: 0x04, width: 2)
            }
        }

        // A command in the queue's next slot: an opcode of the queue's, or any; its PRPs at the buffer, the lists, or
        // any address; and its dwords 10 to 15 small, as a block's, or any.
        func command(_ input: inout FuzzInput) {
            let queue = input.choice(5)
            let opcodes = queue == 0 ? adminOpcodes : ioOpcodes
            let opcode = input.flag() ? opcodes[input.choice(opcodes.count)] : input.byte()
            var words = [UInt32](repeating: 0, count: 16)
            words[0] = UInt32(opcode) | UInt32(input.byte() & 0xC0) << 8 | identifier << 16
            identifier &+= 1
            words[1] = input.flag() ? [0, 1, 2, 0xFFFF_FFFF][input.choice(4)] : input.integer(UInt32.self)
            for word in [6, 8] {
                let prp: UInt64
                switch input.choice(3) {
                case 0: prp = address(buffer) + UInt64(input.byte()) * 0x200
                case 1: prp = address(lists) + UInt64(input.byte()) * 8
                default: prp = ram.address(&input)
                }
                words[word] = UInt32(truncatingIfNeeded: prp)
                words[word + 1] = UInt32(truncatingIfNeeded: prp >> 32)
            }
            if input.flag() {
                for word in 10...15 { words[word] = input.integer(UInt32.self) }
            } else {
                words[10] = UInt32(input.byte())
                words[11] = UInt32(input.byte())
                words[12] = UInt32(input.byte()) | UInt32(input.byte()) << 24
            }
            place(words, queue: queue)
            if input.flag() {
                write(0x1000 + UInt64(queue * 8), UInt64(placed[queue, default: 0] % (sizes[queue]?.submission ?? 16)))
            }
        }

        func place(_ words: [UInt32], queue: Int) {
            var command = Data(count: 64)
            command.withUnsafeMutableBytes { bytes in
                for (index, word) in words.enumerated() {
                    bytes.storeBytes(of: word.littleEndian, toByteOffset: index * 4, as: UInt32.self)
                }
            }
            let slot = placed[queue, default: 0]
            let size = sizes[queue]?.submission ?? 16
            ram.memory.write(command, at: address(submissionBase(queue)) + UInt64(slot % size * 64))
            placed[queue] = slot + 1
        }

        // Create I/O Completion Queue and Create I/O Submission Queue, each waited for.
        func createQueues(_ input: inout FuzzInput) {
            let id = input.choice(4) + 1
            let size = Int(input.byte() % 64) + 2
            let vector = UInt32(input.byte() % 32)
            let interrupts: UInt32 = input.flag() ? 0b10 : 0
            ram.memory.write(Data(count: size * 16), at: address(completionBase(id)))
            for (opcode, base, extra) in [
                (UInt32(0x05), completionBase(id), vector << 16 | interrupts),
                (0x01, submissionBase(id), UInt32(id) << 16),
            ] {
                var words = [UInt32](repeating: 0, count: 16)
                words[0] = opcode | identifier << 16
                identifier &+= 1
                words[6] = UInt32(truncatingIfNeeded: address(base))
                words[7] = UInt32(truncatingIfNeeded: address(base) >> 32)
                words[10] = UInt32(id) | UInt32(size - 1) << 16
                words[11] = 1 | extra
                place(words, queue: 0)
                write(0x1000, UInt64(placed[0, default: 0] % (sizes[0]?.submission ?? 16)))
                _ = wait(queue: 0, for: .milliseconds(100))
            }
            sizes[id] = (size, size)
            placed[id] = 0
            read[id] = 0
        }

        // The completion queue's next entry, once its phase tag says the controller wrote it; then the head doorbell.
        // A driver waits only on a completion queue it made.
        func wait(queue: Int, for limit: Duration) -> Bool {
            guard let size = sizes[queue]?.completion else { return false }
            let count = read[queue, default: 0]
            let at = address(completionBase(queue)) + UInt64(count % size * 16)
            let phase: UInt32 = count / size % 2 == 0 ? 1 : 0
            let deadline = ContinuousClock.now + limit
            while ram.memory.load(UInt32.self, at: at + 12).map({ $0 >> 16 & 1 }) != phase {
                guard ContinuousClock.now < deadline else { return false }
                Thread.sleep(forTimeInterval: 0.0002)
            }
            read[queue] = count + 1
            write(0x1000 + UInt64(queue * 8 + 4), UInt64((count + 1) % size))
            return true
        }
    }

    // MARK: - Seeds, as NVMeTests drive the controller

    struct Program {
        var program = FuzzProgram()

        init(deallocates: Bool = true) {
            program.flag(deallocates)
        }

        mutating func operation(_ operation: Operation) {
            program.choice(operation.rawValue, of: Operation.allCases.count)
        }

        mutating func enable() {
            operation(.enable)
            program.byte(15)
            program.byte(15)
            program.flag(true)
            program.flag(true)
            program.byte(0)
        }

        // `prp` 0 is the buffer at a 512-byte step, 1 a list's entry.
        mutating func command(
            queue: Int, _ opcode: UInt8, namespace: Int = 0, prp1: (Int, UInt8) = (0, 0), prp2: (Int, UInt8) = (0, 0),
            _ words: [UInt32] = []
        ) {
            operation(.command)
            program.choice(queue, of: 5)
            let opcodes = queue == 0 ? adminOpcodes : ioOpcodes
            program.flag(true)
            program.choice(opcodes.firstIndex(of: opcode) ?? 0, of: opcodes.count)
            program.byte(0)
            program.flag(true)
            program.choice(namespace, of: 4)
            for (kind, step) in [prp1, prp2] {
                program.choice(kind, of: 3)
                program.byte(step)
            }
            program.flag(true)
            for word in 10...15 { program.integer(words.indices.contains(word - 10) ? words[word - 10] : 0) }
            program.flag(true)
        }

        mutating func createQueues(_ id: Int, size: UInt8 = 14, vector: UInt8 = 1) {
            operation(.createQueues)
            program.choice(id - 1, of: 4)
            program.byte(size)
            program.byte(vector)
            program.flag(true)
        }

        mutating func wait(_ queue: Int) {
            operation(.wait)
            program.choice(queue, of: 5)
            program.choice(2, of: 3)
        }

        mutating func poke(_ offset: UInt64, _ bytes: [UInt8]) {
            operation(.poke)
            program.poke(offset, bytes)
        }

        mutating func register(_ offset: UInt64, _ value: UInt64) {
            operation(.register)
            program.flag(true)
            program.choice(registers.firstIndex(of: offset) ?? 0, of: registers.count)
            program.flag(false)
            program.flag(true)
            program.integer(value)
        }
    }

    static func entries(_ values: [UInt64]) -> [UInt8] {
        values.flatMap { value in withUnsafeBytes(of: value.littleEndian, Array.init) }
    }

    static var commandSeeds: [FuzzSeed] {
        // Identify, log pages and features on the admin queue.
        var admin = Program()
        admin.enable()
        admin.command(queue: 0, 0x06, [1])
        admin.wait(0)
        admin.command(queue: 0, 0x06, namespace: 1, [0])
        admin.wait(0)
        admin.command(queue: 0, 0x06, namespace: 1, [3])
        admin.wait(0)
        admin.command(queue: 0, 0x02, [0x02 | 127 << 16])
        admin.wait(0)
        admin.command(queue: 0, 0x09, [0x07, 3 << 16 | 3])
        admin.wait(0)
        admin.command(queue: 0, 0x09, [0x06, 0])
        admin.wait(0)
        admin.command(queue: 0, 0x0A, [0x08])
        admin.wait(0)
        admin.command(queue: 0, 0x0C)
        admin.command(queue: 0, 0x08, [1])
        admin.wait(0)

        // Reads and writes of blocks, with FUA, through PRP lists, then a flush.
        var io = Program()
        io.enable()
        io.createQueues(1)
        io.command(queue: 1, 0x01, namespace: 1, [1, 0, 0])
        io.wait(1)
        io.command(queue: 1, 0x02, namespace: 1, [1, 0, 0])
        io.wait(1)
        io.command(queue: 1, 0x01, namespace: 1, [8, 0, 7 | 1 << 30])
        io.wait(1)
        io.poke(lists, entries([FuzzRAM.base + buffer + 0x1000, FuzzRAM.base + buffer + 0x2000]))
        io.command(queue: 1, 0x02, namespace: 1, prp2: (1, 0), [0, 0, 23])
        io.wait(1)
        io.command(queue: 1, 0x00, namespace: 3)
        io.wait(1)

        // Write Zeroes with DEAC and Dataset Management's ranges, then the queues deleted.
        var trim = Program()
        trim.enable()
        trim.createQueues(2, size: 6, vector: 2)
        trim.command(queue: 2, 0x08, namespace: 1, [8, 0, 15 | 1 << 25])
        trim.wait(2)
        var ranges: [UInt8] = []
        for (start, count) in [(UInt64(16), UInt32(8)), (40, 24)] {
            ranges += withUnsafeBytes(of: UInt32(0).littleEndian, Array.init)
            ranges += withUnsafeBytes(of: count.littleEndian, Array.init)
            ranges += withUnsafeBytes(of: start.littleEndian, Array.init)
        }
        trim.poke(buffer, ranges)
        trim.command(queue: 2, 0x09, namespace: 1, [1, 1 << 2])
        trim.wait(2)
        trim.command(queue: 0, 0x00, [2])
        trim.wait(0)
        trim.command(queue: 0, 0x04, [2])
        trim.wait(0)

        // CC.EN cleared while a command is under way, then enabled again; then a shutdown.
        var reset = Program()
        reset.enable()
        reset.createQueues(1)
        reset.command(queue: 1, 0x01, namespace: 1, [2, 0, 0])
        reset.register(0x14, 0)
        reset.enable()
        reset.command(queue: 0, 0x06, [1])
        reset.wait(0)
        reset.register(0x14, 1 | 6 << 16 | 4 << 20 | 1 << 14)

        return [
            FuzzSeed("admin", admin.program.bytes), FuzzSeed("reads-and-writes", io.program.bytes),
            FuzzSeed("deallocation", trim.program.bytes), FuzzSeed("reset-and-shutdown", reset.program.bytes),
        ]
    }

    static var prpSeeds: [FuzzSeed] {
        var program = FuzzProgram()
        // A list of 8 entries, then commands of one page, two pages and a list, from a page's start and its middle.
        program.choice(0, of: 3)
        program.poke(0x2000, entries((0..<8).map { FuzzRAM.base + 0x4000 + UInt64($0) * 0x1000 }))
        for (length, prp1, prp2) in [
            (512, UInt64(0x1000), UInt64(0)), (8192, 0x1200, 0x3000), (32768, 0x1000, 0x2000), (4096, 0x1800, 0x3000),
        ] {
            program.choice(1, of: 3)
            program.flag(true)
            program.integer(UInt16(length))
            program.address(FuzzRAM.base + prp1)
            program.address(FuzzRAM.base + prp2)
        }
        // Dataset Management's ranges, joined and rounded to 4 KiB blocks.
        program.choice(2, of: 3)
        var list: [UInt8] = []
        for (start, count) in [(UInt64(16), UInt32(8)), (20, 40), (100, 1)] {
            list += withUnsafeBytes(of: UInt32(0).littleEndian, Array.init)
            list += withUnsafeBytes(of: count.littleEndian, Array.init)
            list += withUnsafeBytes(of: start.littleEndian, Array.init)
        }
        program.bytes(list)
        program.flag(true)
        program.integer(UInt32(2048))
        program.flag(false)
        program.choice(3, of: 12)
        return [FuzzSeed("lists-and-ranges", program.bytes)]
    }
}
