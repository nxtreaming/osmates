import Darwin
import Foundation

// An NVMe controller (NVM Express Base 1.4) with one namespace backed by a disk image.
final class NVMeController: PCIFunction, @unchecked Sendable {
    // Queue and register state is guarded by `queues`.
    private struct Queue {
        var base: UInt64
        var size: Int
        var head = 0
        var tail = 0
        var phase = true
        var completionQueue = 0
        var interrupts = true
        var vector = 0
    }

    private struct State {
        var configuration: UInt32 = 0
        var status: UInt32 = 0
        var adminAttributes: UInt32 = 0
        var adminSubmission: UInt64 = 0
        var adminCompletion: UInt64 = 0
        var interruptMask: UInt32 = 0
        var writeCache = true
        // Asynchronous Event Requests, which complete only when an event happens, and none ever does.
        var eventRequests: [UInt16] = []
        var submission: [Int: Queue] = [:]
        var completion: [Int: Queue] = [:]
    }

    private let queues = NSLock()
    private var state = State()
    private let memory: GuestMemory
    private let disk: Int32
    private let blocks: UInt64
    private let readOnly: Bool
    private let serial: String
    private let namespaceUUID: UUID
    static let blockSize = 512
    // A vector for the admin queue and one for each of up to 31 I/O completion queues.
    static let vectors = 32
    private static let pageSize = 4096

    init(
        memory: GuestMemory, disk url: URL, readOnly: Bool, serial: String, namespaceUUID: UUID,
        interruptLine: @escaping @Sendable (Bool) -> Void, sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    )
        throws
    {
        disk = open(url.path, readOnly ? O_RDONLY : O_RDWR)
        guard disk >= 0 else { throw HypervisorError.firmwareUnavailable(url.path, String(cString: strerror(errno))) }
        blocks = UInt64(max(0, lseek(disk, 0, SEEK_END))) / UInt64(Self.blockSize)
        self.memory = memory
        self.readOnly = readOnly
        self.serial = serial
        self.namespaceUUID = namespaceUUID
        super.init(
            vendor: 0x1B36, device: 0x0010, classCode: 0x01_0802,
            bars: [0: BAR(size: 0x4000, is64Bit: true)],
            messageTable: MessageTable(bar: 0, table: 0x2000, pending: 0x3000, vectors: Self.vectors),
            interruptLine: interruptLine, sendMessage: sendMessage)
    }

    deinit {
        close(disk)
    }

    // A controller fresh from power-on: disabled, without queues.
    override func resetDevice() {
        queues.withLock { state = State() }
    }

    // MARK: - Registers

    override func readBAR(_ index: Int, at offset: UInt64, width: Int) -> UInt64 {
        if let value = readMessageTable(index, at: offset, width: width) { return value }
        return queues.withLock {
            switch offset {
            case 0x00:
                // 1024 entries a queue, contiguous queues, a timeout of 2 seconds, the NVM command set, 4 KiB pages.
                let capabilities: UInt64 = 1023 | 1 << 16 | 4 << 24 | 1 << 37
                return width == 4 ? capabilities & 0xFFFF_FFFF : capabilities
            case 0x04: return 1 << 5
            case 0x08: return 0x0001_0400
            case 0x0C, 0x10: return UInt64(state.interruptMask)
            case 0x14: return UInt64(state.configuration)
            case 0x1C: return UInt64(state.status)
            case 0x24: return UInt64(state.adminAttributes)
            case 0x28: return width == 4 ? state.adminSubmission & 0xFFFF_FFFF : state.adminSubmission
            case 0x2C: return state.adminSubmission >> 32
            case 0x30: return width == 4 ? state.adminCompletion & 0xFFFF_FFFF : state.adminCompletion
            case 0x34: return state.adminCompletion >> 32
            default: return 0
            }
        }
    }

    override func writeBAR(_ index: Int, _ value: UInt64, at offset: UInt64, width: Int) {
        if writeMessageTable(index, value, at: offset, width: width) { return }
        // The line follows the registers under the lock, so that two vCPUs cannot set it out of order.
        queues.withLock {
            switch offset {
            case 0x0C: state.interruptMask |= UInt32(truncatingIfNeeded: value)
            case 0x10: state.interruptMask &= ~UInt32(truncatingIfNeeded: value)
            case 0x14: configure(UInt32(truncatingIfNeeded: value))
            case 0x24: state.adminAttributes = UInt32(truncatingIfNeeded: value)
            case 0x28: state.adminSubmission = width == 8 ? value : (state.adminSubmission & ~0xFFFF_FFFF) | value
            case 0x2C: state.adminSubmission = (state.adminSubmission & 0xFFFF_FFFF) | value << 32
            case 0x30: state.adminCompletion = width == 8 ? value : (state.adminCompletion & ~0xFFFF_FFFF) | value
            case 0x34: state.adminCompletion = (state.adminCompletion & 0xFFFF_FFFF) | value << 32
            case 0x1000...:
                let doorbell = Int(offset - 0x1000) / 4
                let queue = doorbell / 2
                if doorbell % 2 == 0 {
                    state.submission[queue]?.tail = Int(value & 0xFFFF)
                    process(queue)
                } else {
                    state.completion[queue]?.head = Int(value & 0xFFFF)
                }
            default: break
            }
            raiseInterrupt(pendingInterrupt)
        }
    }

    // Enabling creates the admin queues; disabling resets the controller; a shutdown request completes at once.
    private func configure(_ value: UInt32) {
        let enabling = value & 1 != 0 && state.configuration & 1 == 0
        let disabling = value & 1 == 0 && state.configuration & 1 != 0
        state.configuration = value
        if enabling {
            state.submission = [
                0: Queue(base: state.adminSubmission, size: Int(state.adminAttributes & 0xFFF) + 1)
            ]
            state.completion = [
                0: Queue(base: state.adminCompletion, size: Int(state.adminAttributes >> 16 & 0xFFF) + 1)
            ]
            state.status = 1
        } else if disabling {
            state.submission = [:]
            state.completion = [:]
            state.eventRequests = []
            state.status = 0
        }
        if value >> 14 & 0b11 != 0 {
            state.status = (state.status & ~0b1100) | 0b1000
        }
    }

    // INTMS bit 0 masks the pin-based interrupt (3.1.3, 3.1.4).
    private var pendingInterrupt: Bool {
        state.interruptMask & 1 == 0 && state.completion.values.contains { $0.interrupts && $0.head != $0.tail }
    }

    // MARK: - Commands

    private func process(_ queueID: Int) {
        guard busMasterEnabled, var queue = state.submission[queueID] else { return }
        while queue.head != queue.tail {
            guard let command = memory.read(queue.base + UInt64(queue.head * 64), count: 64) else { break }
            queue.head = (queue.head + 1) % queue.size
            state.submission[queueID] = queue
            let words = command.withUnsafeBytes { bytes in
                (0..<16).map { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
            }
            guard let (status, result) = queueID == 0 ? administer(words) : execute(words) else { continue }
            complete(
                queue: queue.completionQueue, submission: queueID, head: queue.head, id: UInt16(words[0] >> 16),
                status: status, result: result)
        }
    }

    private func complete(queue: Int, submission: Int, head: Int, id: UInt16, status: UInt16, result: UInt32) {
        guard var completion = state.completion[queue] else { return }
        var entry = Data(count: 16)
        entry.withUnsafeMutableBytes { bytes in
            bytes.storeBytes(of: result, toByteOffset: 0, as: UInt32.self)
            bytes.storeBytes(of: UInt32(head) | UInt32(submission) << 16, toByteOffset: 8, as: UInt32.self)
            bytes.storeBytes(
                of: UInt32(id) | (completion.phase ? 1 << 16 : 0) | UInt32(status) << 17, toByteOffset: 12,
                as: UInt32.self)
        }
        memory.write(entry, at: completion.base + UInt64(completion.tail * 16))
        completion.tail += 1
        if completion.tail == completion.size {
            completion.tail = 0
            completion.phase.toggle()
        }
        state.completion[queue] = completion
        if completion.interrupts {
            _ = signal(vector: completion.vector)
        }
    }

    private static let success: UInt16 = 0
    private static let invalidOpcode: UInt16 = 0x01
    private static let invalidField: UInt16 = 0x02
    private static let dataTransferError: UInt16 = 0x04
    private static let invalidQueue: UInt16 = 0x101
    private static let eventRequestLimitExceeded: UInt16 = 0x105
    private static let invalidLogPage: UInt16 = 0x109
    // AERL in the controller's identity, plus one.
    private static let eventRequestLimit = 4

    // The status and result of an admin command, or nil while it stays outstanding.
    private func administer(_ words: [UInt32]) -> (UInt16, UInt32)? {
        let prp1 = UInt64(words[6]) | UInt64(words[7]) << 32
        let prp2 = UInt64(words[8]) | UInt64(words[9]) << 32
        switch words[0] & 0xFF {
        case 0x06:
            guard let data = identify(words[10] & 0xFF, namespace: words[1]) else { return (Self.invalidField, 0) }
            return transfer(data, toGuest: true, prp1: prp1, prp2: prp2)
                ? (Self.success, 0) : (Self.dataTransferError, 0)
        case 0x05:
            let id = Int(words[10] & 0xFFFF)
            guard id > 0, words[11] & 1 != 0 else { return (Self.invalidQueue, 0) }
            state.completion[id] = Queue(
                base: prp1, size: Int(words[10] >> 16) + 1, interrupts: words[11] & 0b10 != 0,
                vector: Int(words[11] >> 16))
            return (Self.success, 0)
        case 0x01:
            let id = Int(words[10] & 0xFFFF)
            let completion = Int(words[11] >> 16)
            guard id > 0, words[11] & 1 != 0, state.completion[completion] != nil else { return (Self.invalidQueue, 0) }
            state.submission[id] = Queue(base: prp1, size: Int(words[10] >> 16) + 1, completionQueue: completion)
            return (Self.success, 0)
        case 0x00:
            state.submission[Int(words[10] & 0xFFFF)] = nil
            return (Self.success, 0)
        case 0x04:
            state.completion[Int(words[10] & 0xFFFF)] = nil
            return (Self.success, 0)
        case 0x09, 0x0A:
            let isSet = words[0] & 0xFF == 0x09
            switch words[10] & 0xFF {
            case 0x06:
                if isSet { state.writeCache = words[11] & 1 != 0 }
                return (Self.success, state.writeCache ? 1 : 0)
            // Number of queues: 64 submission and 64 completion queues, counted from zero.
            case 0x07: return (Self.success, 63 << 16 | 63)
            default: return (Self.success, 0)
            }
        case 0x02:
            guard let page = logPage(UInt8(words[10] & 0xFF)) else { return (Self.invalidLogPage, 0) }
            let length = ((Int(words[11] & 0xFFFF) << 16 | Int(words[10] >> 16)) + 1) * 4
            let offset = Int(UInt64(words[12]) | UInt64(words[13]) << 32)
            guard offset % 4 == 0, offset <= page.count else { return (Self.invalidField, 0) }
            var data = page.dropFirst(offset).prefix(length)
            data.append(Data(count: length - data.count))
            return transfer(Data(data), toGuest: true, prp1: prp1, prp2: prp2)
                ? (Self.success, 0) : (Self.dataTransferError, 0)
        case 0x0C:
            guard state.eventRequests.count < Self.eventRequestLimit else {
                return (Self.eventRequestLimitExceeded, 0)
            }
            state.eventRequests.append(UInt16(words[0] >> 16))
            return nil
        default:
            return (Self.invalidOpcode, 0)
        }
    }

    private func execute(_ words: [UInt32]) -> (UInt16, UInt32)? {
        let prp1 = UInt64(words[6]) | UInt64(words[7]) << 32
        let prp2 = UInt64(words[8]) | UInt64(words[9]) << 32
        let start = UInt64(words[10]) | UInt64(words[11]) << 32
        let count = UInt64(words[12] & 0xFFFF) + 1
        switch words[0] & 0xFF {
        case 0x00:
            return fsync(disk) == 0 ? (Self.success, 0) : (Self.dataTransferError, 0)
        case 0x01, 0x02:
            guard words[1] == 1, start + count <= blocks else { return (0x80, 0) }
            let isWrite = words[0] & 0xFF == 0x01
            if isWrite, readOnly { return (0x280, 0) }
            let length = Int(count) * Self.blockSize
            let offset = off_t(start) * off_t(Self.blockSize)
            if isWrite {
                guard let data = gather(length, prp1: prp1, prp2: prp2),
                    data.withUnsafeBytes({ pwrite(disk, $0.baseAddress, length, offset) }) == length,
                    state.writeCache || fsync(disk) == 0
                else { return (Self.dataTransferError, 0) }
            } else {
                var data = Data(count: length)
                guard data.withUnsafeMutableBytes({ pread(disk, $0.baseAddress, length, offset) }) == length,
                    transfer(data, toGuest: true, prp1: prp1, prp2: prp2)
                else { return (Self.dataTransferError, 0) }
            }
            return (Self.success, 0)
        case 0x09:
            return (Self.success, 0)
        default:
            return (Self.invalidOpcode, 0)
        }
    }

    // MARK: - Data

    // PRP1, then PRP2 or the PRP list it points to, chained through the last entry of each full list page.
    private func pages(_ length: Int, prp1: UInt64, prp2: UInt64) -> [(UInt64, Int)]? {
        var pages: [(UInt64, Int)] = []
        let first = min(length, Self.pageSize - Int(prp1 % UInt64(Self.pageSize)))
        pages.append((prp1, first))
        var left = length - first
        if left == 0 { return pages }
        if left <= Self.pageSize {
            pages.append((prp2, left))
            return pages
        }
        var list = prp2
        while left > 0 {
            let entries = (Self.pageSize - Int(list % UInt64(Self.pageSize))) / 8
            guard let data = memory.read(list, count: entries * 8) else { return nil }
            for index in 0..<entries where left > 0 {
                let entry = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: index * 8, as: UInt64.self) }
                if index == entries - 1, left > Self.pageSize {
                    list = entry
                    break
                }
                let count = min(left, Self.pageSize)
                pages.append((entry, count))
                left -= count
            }
        }
        return pages
    }

    private func transfer(_ data: Data, toGuest: Bool, prp1: UInt64, prp2: UInt64) -> Bool {
        guard let pages = pages(data.count, prp1: prp1, prp2: prp2) else { return false }
        var offset = 0
        for (address, count) in pages {
            guard memory.write(data.subdata(in: offset..<offset + count), at: address) else { return false }
            offset += count
        }
        return true
    }

    private func gather(_ length: Int, prp1: UInt64, prp2: UInt64) -> Data? {
        guard let pages = pages(length, prp1: prp1, prp2: prp2) else { return nil }
        var data = Data(capacity: length)
        for (address, count) in pages {
            guard let chunk = memory.read(address, count: count) else { return nil }
            data.append(chunk)
        }
        return data
    }

    // The log pages every controller has (5.14.1): no errors, a healthy device, and one firmware slot.
    private func logPage(_ identifier: UInt8) -> Data? {
        switch identifier {
        case 0x01: return Data(count: 64)
        case 0x02: return Data(count: 512)
        case 0x03:
            var page = Data(count: 512)
            page[0] = 1
            page.replaceSubrange(8..<16, with: Array("1.0     ".utf8))
            return page
        default: return nil
        }
    }

    private func identify(_ structure: UInt32, namespace: UInt32) -> Data? {
        var data = Data(count: 4096)
        func put(_ text: String, at offset: Int, length: Int) {
            let bytes =
                Array(text.utf8.prefix(length)) + [UInt8](repeating: 0x20, count: max(0, length - text.utf8.count))
            data.replaceSubrange(offset..<offset + length, with: bytes)
        }
        func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            data.withUnsafeMutableBytes { $0.storeBytes(of: value.littleEndian, toByteOffset: offset, as: T.self) }
        }
        switch structure {
        case 0x00:
            guard namespace == 1 else { return nil }
            put(blocks, at: 0)
            put(blocks, at: 8)
            put(blocks, at: 16)
            // One LBA format: 512-byte blocks.
            put(UInt32(9) << 16, at: 128)
        case 0x01:
            put(UInt16(0x1B36), at: 0)
            put(UInt16(0x1B36), at: 2)
            put(serial, at: 4, length: 20)
            put("OSMates NVMe", at: 24, length: 40)
            put("1.0", at: 64, length: 8)
            data[72] = 6
            // 2^5 pages, 128 KiB, a transfer at most.
            data[77] = 5
            put(UInt32(0x0001_0400), at: 80)
            // AERL: four Asynchronous Event Requests outstanding at most.
            data[259] = UInt8(Self.eventRequestLimit - 1)
            data[512] = 0x66
            data[513] = 0x44
            put(UInt32(1), at: 516)
            // A volatile write cache, which the flush command empties.
            data[525] = 1
            // The NQN a controller without one of its own reports (NVM Express Base 1.4, 7.9).
            let qualifiedName =
                String(format: "nqn.2014-08.org.nvmexpress:%04x%04x", 0x1B36, 0x1B36)
                + serial.padding(toLength: 20, withPad: " ", startingAt: 0)
                + "OSMates NVMe".padding(toLength: 40, withPad: " ", startingAt: 0)
            data.replaceSubrange(768..<768 + qualifiedName.utf8.count, with: Array(qualifiedName.utf8))
        case 0x02:
            put(UInt32(1), at: 0)
        case 0x03:
            guard namespace == 1 else { return nil }
            // One Namespace Identification Descriptor: the namespace's UUID.
            data[0] = 3
            data[1] = 16
            data.replaceSubrange(4..<20, with: withUnsafeBytes(of: namespaceUUID.uuid, Array.init))
        default:
            return nil
        }
        return data
    }
}
