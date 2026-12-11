import Darwin
import Foundation
import Synchronization
import os

// NVM Express Base 1.4, whose section numbers these are, with one namespace on a disk image (ADR-0046, ADR-0075).
final class NVMeController: PCIFunction, StatefulDevice, @unchecked Sendable {
    // `registers` guards the registers, features, queue tables and flags; `progress`, what waits for room.
    struct Registers: Codable, Equatable, Sendable {
        var configuration: UInt32 = 0
        var status: UInt32 = 0
        var adminAttributes: UInt32 = 0
        var adminSubmission: UInt64 = 0
        var adminCompletion: UInt64 = 0
        var interruptMask: UInt32 = 0
    }

    // What a reset clears along with the queues.
    private struct Features {
        // Number of Queues, fixed by the first Set Features after a reset (5.21.1.7).
        var queueAllocation: (submission: Int, completion: Int)?
        var hasCreatedQueues = false
        var coalescing: UInt32 = 0
        var vectorConfiguration: [Int: UInt32] = [:]
        // Asynchronous Event Requests, which complete only when an event happens, and none ever does.
        var eventRequests: [UInt16] = []
    }

    // A command taken from a queue, and the generation that took it.
    private struct Fetched: Sendable {
        var queue: NVMeSubmissionQueue
        var identifier: UInt16
        var generation: Int
    }

    private struct Transfer: Sendable {
        enum Source: Sendable {
            case guest(GuestRanges)
            case zeros(Int)
        }

        var isWrite: Bool
        var source: Source
        var offset: UInt64
        var forceUnitAccess: Bool
        // A write that completes only after a sync: FUA, or the cache off.
        var synchronizes: Bool
        // The pieces of the same command that follow this one.
        var rest: [Transfer] = []

        var count: Int {
            switch source {
            case .guest(let ranges): ranges.count
            case .zeros(let count): count
            }
        }

        var range: Range<UInt64> { offset..<offset + UInt64(count) }

        func advanced(by count: Int) -> Self {
            var next = self
            switch source {
            case .guest(let ranges): next.source = .guest(ranges.dropping(count))
            case .zeros(let left): next.source = .zeros(left - count)
            }
            next.offset += UInt64(count)
            return next
        }

        var next: Transfer? {
            guard var next = rest.first else { return nil }
            next.rest = Array(rest.dropFirst())
            return next
        }
    }

    // Write Zeroes (6.17): `hole`, whole blocks of the volume inside `range`, when the command deallocates.
    private struct Zeroing: Sendable {
        var range: Range<UInt64>
        var hole: Range<UInt64>?
        var synchronizes: Bool
    }

    private enum Work: Sendable {
        case transfer(Transfer)
        // Dataset Management's ranges, sorted, apart and in whole blocks of the volume.
        case deallocate([Range<UInt64>], synchronizes: Bool)
        case zeroes(Zeroing)
        case flush
        case complete(UInt16)
    }

    // Something that waits for a sync.
    private struct Waiter: Sendable {
        var generation: Int
        // A command's, which a quiesce waits for unless it is held.
        var isCommand: Bool
        var resume: @Sendable (SyncResult) -> Void
    }

    // What the volume had no room for, tried again in order.
    private enum Held: Sendable {
        case write(Fetched, Transfer)
        case sync([Waiter])

        var commands: Int {
            switch self {
            case .write: 1
            case .sync(let waiters): waiters.count(where: \.isCommand)
            }
        }
    }

    private let memory: GuestMemory
    private let storage: any BlockStorage
    private let blocks: UInt64
    private let serial: String
    private let namespaceUUID: UUID
    private let subsystemUUID: UUID
    private let adminQueue: DispatchQueue
    // Where every completion queue signals and posts what it held.
    private let interruptQueue: DispatchQueue
    private let notices: DispatchQueue
    // Where CC.SHN waits for the commands and the sync, so that the admin queue never waits for the host.
    private let shutdowns: DispatchQueue
    private let pool: BlockIOThreads
    private let writes: RunningWrites
    let group: SynchronizationGroup
    private let retryInterval: DispatchTimeInterval
    private let stalled: @Sendable (String) -> Void
    private let recovered: @Sendable () -> Void
    private let generation = Atomic(0)
    private let writeCache = Atomic(true)
    // Whether Identify offers Dataset Management: fixed at power-on by the volume, and kept by a restore (ADR-0075).
    private let offersDeallocation: Atomic<Bool>
    private let reportedLeftRanges = Atomic(false)
    private let reportedFailedDeallocation = Atomic(false)

    private let registers = NSLock()
    private var state = Registers()
    private var features = Features()
    private var submissionQueues: [Int: NVMeSubmissionQueue] = [:]
    private var completionQueues: [Int: NVMeCompletionQueue] = [:]
    // CC.EN went to 0, and CSTS.RDY waits for the admin command and the copies of guest memory under way.
    private var isSettling = false
    private var isQuiesced = false
    private var isClosed = false

    private let progress = NSCondition()
    private var held: [Held] = []
    private var heldCommands = 0
    // I/O commands taken and not completed, held ones too; a quiesce waits for those not held.
    private let active = Atomic(0)
    private let quiesces = Atomic(0)
    private var isStalled = false
    private var isRetryScheduled = false

    // Copies between guest memory and the I/O threads' buffers under way, which a reset waits for.
    private let copies = Atomic(0)
    private let copyWaits = Atomic(0)
    private let copied = NSCondition()
    // Reads and writes in a host call.
    private let hostCalls = Atomic(0)
    // What the guest's writes put in the image, which a Windows stop watches for progress (ADR-0060).
    private let written = Atomic<UInt64>(0)

    static let blockSize = 512
    // A vector for the admin queue and one for each of up to 31 I/O completion queues.
    static let vectors = 32
    static let pageSize = 4096
    static let largestQueue = 1024
    static let queueLimit = 64
    static let threads = 32
    // MDTS: 2^5 pages.
    static let largestTransfer = 32 * pageSize
    // What Write Zeroes writes from, a piece at a time.
    private static let zeros = [UInt8](repeating: 0, count: 1 << 20)
    // AERL in the controller's identity, plus one.
    private static let eventRequestLimit = 4
    private static let slowHostCall = Duration.seconds(5)
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    // `recovered` follows `stalled` once what waited for room has gone through.
    init(
        memory: GuestMemory, storage: any BlockStorage, serial: String, namespaceUUID: UUID, subsystemUUID: UUID,
        interruptLine: @escaping @Sendable (Bool) -> Void, sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void,
        retryInterval: DispatchTimeInterval = .seconds(2),
        stalled: @escaping @Sendable (String) -> Void = { _ in }, recovered: @escaping @Sendable () -> Void = {}
    ) {
        self.memory = memory
        self.storage = storage
        blocks = storage.size / UInt64(Self.blockSize)
        offersDeallocation = Atomic(storage.deallocationBlock != nil)
        self.serial = serial
        self.namespaceUUID = namespaceUUID
        self.subsystemUUID = subsystemUUID
        adminQueue = DispatchQueue(label: "com.osmates.hypervisor.nvme.\(serial)")
        interruptQueue = DispatchQueue(label: "com.osmates.hypervisor.nvme.\(serial).interrupts")
        notices = DispatchQueue(label: "com.osmates.hypervisor.nvme.\(serial).notices")
        shutdowns = DispatchQueue(label: "com.osmates.hypervisor.nvme.\(serial).shutdown")
        pool = BlockIOThreads(name: "NVMe \(serial)", count: Self.threads, bufferSize: Self.largestTransfer)
        // Half the threads, so that reads always have some.
        writes = RunningWrites(share: Self.threads / 2)
        group = SynchronizationGroup(
            storage: storage, label: "com.osmates.hypervisor.nvme.\(serial).sync", name: serial)
        self.retryInterval = retryInterval
        self.stalled = stalled
        self.recovered = recovered
        super.init(
            vendor: DeviceIdentifiers.nvme.vendor, device: DeviceIdentifiers.nvme.device, classCode: 0x01_0802,
            bars: [0: BAR(size: 0x4000, is64Bit: true)],
            messageTable: MessageTable(bar: 0, table: 0x2000, pending: 0x3000, vectors: Self.vectors),
            interruptLine: interruptLine, sendMessage: sendMessage)
    }

    var path: String { storage.path }
    var isReadOnly: Bool { storage.isReadOnly }

    // A controller fresh from power-on: disabled and without queues, once no admin command and no copy of guest
    // memory is under way. Transfers still in a host call go on and are dropped when they return.
    override func resetDevice() {
        let dropped = registers.withLock {
            state = Registers()
            isSettling = false
            return resetQueues(notifying: true).dropped
        }
        run(dropped)
        adminQueue.sync {}
        waitForCopies()
        noteTransfersLeftRunning()
    }

    // Once this returns, no host call runs, no guest memory is touched and no interrupt raised; what waits for room
    // is dropped. The image is closed too, so that a bundle deleted once its machine stopped is freed by the trash, not
    // by the worker's exit (ADR-0053).
    func close() {
        let dropped = registers.withLock {
            isClosed = true
            return resetQueues(notifying: false).dropped
        }
        run(dropped)
        adminQueue.sync {}
        pool.stop()
        shutdowns.sync {}
        group.close()
        interruptQueue.sync {}
        storage.close()
    }

    // With `registers` held: a new generation, without queues or what waits for room. `dropped` finishes the commands
    // that waited for a write of an earlier generation; the caller runs it once `registers` is free.
    private func resetQueues(notifying: Bool) -> (generation: Int, dropped: [@Sendable () -> Void]) {
        // The generation and the stall change in one hold: a retry whose write the new generation dropped found nothing
        // held and the stall still on, and reported it over, after a close too.
        let next = progress.withLock { () -> Int in
            let next = generation.wrappingAdd(1, ordering: .sequentiallyConsistent).newValue
            active.subtract(heldCommands, ordering: .sequentiallyConsistent)
            heldCommands = 0
            held = []
            if notifying {
                markStalled(false)
            } else {
                isStalled = false
            }
            progress.broadcast()
            return next
        }
        let dropped = writes.reset(to: next)
        for queue in submissionQueues.values {
            queue.deactivate()
        }
        for queue in completionQueues.values {
            queue.deactivate()
        }
        submissionQueues = [:]
        completionQueues = [:]
        features = Features()
        writeCache.store(true, ordering: .relaxed)
        return (next, dropped)
    }

    private func run(_ jobs: [@Sendable () -> Void]) {
        for job in jobs {
            job()
        }
    }

    // MARK: - Registers

    override func readBAR(_ index: Int, at offset: UInt64, width: Int) -> UInt64 {
        if let value = readMessageTable(index, at: offset, width: width) { return value }
        return registers.withLock {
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
        if offset >= 0x1000 {
            ring(Int(offset - 0x1000) / 4, Int(value & 0xFFFF))
            return
        }
        let work = registers.withLock { () -> ConfigurationWork in
            switch offset {
            case 0x0C: state.interruptMask |= UInt32(truncatingIfNeeded: value)
            case 0x10: state.interruptMask &= ~UInt32(truncatingIfNeeded: value)
            case 0x14: return configure(UInt32(truncatingIfNeeded: value))
            case 0x24: state.adminAttributes = UInt32(truncatingIfNeeded: value)
            case 0x28: state.adminSubmission = width == 8 ? value : (state.adminSubmission & ~0xFFFF_FFFF) | value
            case 0x2C: state.adminSubmission = (state.adminSubmission & 0xFFFF_FFFF) | value << 32
            case 0x30: state.adminCompletion = width == 8 ? value : (state.adminCompletion & ~0xFFFF_FFFF) | value
            case 0x34: state.adminCompletion = (state.adminCompletion & 0xFFFF_FFFF) | value << 32
            default: break
            }
            return .none
        }
        switch work {
        case .none:
            break
        case .settle(let generation, let dropped):
            run(dropped)
            adminQueue.async { [self] in settle(generation) }
        case .shutDown(let generation):
            shutdowns.async { [self] in shutDown(generation) }
        }
        updatePin()
    }

    private enum ConfigurationWork {
        case none
        case settle(Int, dropped: [@Sendable () -> Void])
        case shutDown(Int)
    }

    // CC (3.1.5), with `registers` held. CSTS.RDY clears without waiting for the host (3.1.6, ADR-0052).
    private func configure(_ value: UInt32) -> ConfigurationWork {
        let wasEnabled = state.configuration & 1 != 0
        let notified = state.configuration >> 14 & 0b11 != 0
        state.configuration = value
        if wasEnabled, value & 1 == 0 {
            isSettling = true
            let (generation, dropped) = resetQueues(notifying: true)
            return .settle(generation, dropped: dropped)
        }
        if !wasEnabled, value & 1 != 0, !isSettling {
            enable()
        }
        if !notified, value >> 14 & 0b11 != 0, state.status & 1 != 0 {
            state.status = state.status & ~0b1100 | 0b0100
            return .shutDown(generation.load(ordering: .relaxed))
        }
        return .none
    }

    // With `registers` held. Admin queues outside memory are a fatal controller status.
    private func enable() {
        let completionSize = Int(state.adminAttributes >> 16 & 0xFFF) + 1
        let submissionSize = Int(state.adminAttributes & 0xFFF) + 1
        guard completionSize >= 2, submissionSize >= 2,
            let completion = makeCompletionQueue(
                id: 0, size: completionSize, base: state.adminCompletion, vector: 0, interrupts: true),
            let entries = queueMemory(state.adminSubmission, size: submissionSize * 64)
        else {
            state.status |= 0b10
            return
        }
        completionQueues[0] = completion
        submissionQueues[0] = NVMeSubmissionQueue(
            id: 0, size: submissionSize, generation: generation.load(ordering: .relaxed), base: state.adminSubmission,
            entries: entries, completion: completion, fetching: !isQuiesced)
        state.status = 1
    }

    // On the admin queue, after CC.EN went to 0, so once an admin command under way has ended.
    private func settle(_ generation: Int) {
        waitForCopies()
        noteTransfersLeftRunning()
        registers.withLock {
            guard !isClosed, self.generation.load(ordering: .relaxed) == generation else { return }
            isSettling = false
            state.status = 0
            if state.configuration & 1 != 0 { enable() }
        }
    }

    // On `shutdowns`: CSTS.SHST is 01b until the commands taken have ended, those that wait for a write a reset left
    // running too, and what they wrote is on permanent storage, then 10b (7.6.2). A reset meanwhile ends it.
    private func shutDown(_ generation: Int) {
        quiesces.add(1, ordering: .sequentiallyConsistent)
        let isCurrent = progress.withLock { () -> Bool in
            while active.load(ordering: .sequentiallyConsistent) > heldCommands, self.isCurrent(generation) {
                progress.wait()
            }
            return self.isCurrent(generation)
        }
        quiesces.subtract(1, ordering: .sequentiallyConsistent)
        guard isCurrent else { return }
        synchronize(
            Waiter(generation: generation, isCommand: false) { [self] result in
                if case .failed(let error) = result {
                    Self.logger.error(
                        "NVMe \(self.serial, privacy: .public) could not sync at shutdown: \(String(cString: strerror(error)), privacy: .public)"
                    )
                }
                registers.withLock {
                    guard self.generation.load(ordering: .relaxed) == generation else { return }
                    state.status = state.status & ~0b1100 | 0b1000
                }
            })
    }

    // INTMS bit 0 masks the pin (3.1.3). Under `registers`, so that two threads cannot set it out of order.
    private func updatePin() {
        registers.withLock {
            guard !isClosed else { return }
            let pending = state.interruptMask & 1 == 0 && completionQueues.values.contains { $0.hasEntries }
            raiseInterrupt(pending)
        }
    }

    // MARK: - Doorbells

    // A value outside its queue, or for a queue that does not exist, is ignored.
    private func ring(_ doorbell: Int, _ value: Int) {
        let queueID = doorbell / 2
        if doorbell % 2 == 0 {
            guard let queue = registers.withLock({ submissionQueues[queueID] }), queue.ring(value) else { return }
            startPass(queue)
        } else {
            guard let queue = registers.withLock({ completionQueues[queueID] }) else { return }
            let (postsHeld, signals) = queue.release(head: value)
            if postsHeld {
                queue.dispatch.async { queue.postHeld() }
            }
            if signals { queue.signal() }
            if !messageSignaledInterruptsEnabled { updatePin() }
        }
    }

    // A pass takes one command and starts the next pass on another thread, so a command waits for one thread, not two.
    private func startPass(_ queue: NVMeSubmissionQueue) {
        if queue.id == 0 {
            adminQueue.async { [self] in administerPass(queue) }
        } else if !pool.submit({ [self] buffer in pass(queue, buffer) }) {
            queue.endPass()
        }
    }

    private func administerPass(_ queue: NVMeSubmissionQueue) {
        guard busMasterEnabled else { return queue.endPass() }
        while let (command, continues) = queue.next(counting: false, { $0 }) {
            administer(command, Fetched(queue: queue, identifier: command.identifier, generation: queue.generation))
            if !continues { return }
        }
    }

    // Its commands belong to the generation that created the queue.
    private func pass(_ queue: NVMeSubmissionQueue, _ buffer: UnsafeMutableRawBufferPointer) {
        guard busMasterEnabled else { return queue.endPass() }
        let next = queue.next(counting: true) { command in
            active.add(1, ordering: .sequentiallyConsistent)
            return (command.identifier, prepare(command))
        }
        guard let ((identifier, work), continues) = next else { return }
        if continues { startPass(queue) }
        start(work, Fetched(queue: queue, identifier: identifier, generation: queue.generation), buffer)
    }

    // MARK: - I/O commands

    // What an I/O command asks for, checked against the namespace and its PRPs walked, with the queue's lock held.
    private func prepare(_ command: NVMeCommand) -> Work {
        guard !command.usesSGLs else { return .complete(Status.invalidField) }
        switch command.opcode {
        case 0x00:
            guard command.namespace == 1 || command.namespace == 0xFFFF_FFFF else {
                return .complete(Status.invalidNamespace)
            }
            return .flush
        case 0x01, 0x02:
            guard command.namespace == 1 else { return .complete(Status.invalidNamespace) }
            let isWrite = command.opcode == 0x01
            let start = UInt64(command[10]) | UInt64(command[11]) << 32
            let count = UInt64(command[12] & 0xFFFF) + 1
            guard start < blocks, count <= blocks - start else { return .complete(Status.lbaOutOfRange) }
            let length = Int(count) * Self.blockSize
            guard length <= Self.largestTransfer else { return .complete(Status.invalidField) }
            if isWrite, storage.isReadOnly { return .complete(Status.writeFault) }
            let forceUnitAccess = command[12] & 1 << 30 != 0
            switch Self.ranges(length: length, prp1: command.prp1, prp2: command.prp2, in: memory) {
            case .failure(let failure):
                return .complete(failure.status)
            case .success(let ranges):
                return .transfer(
                    Transfer(
                        isWrite: isWrite, source: .guest(ranges), offset: start * UInt64(Self.blockSize),
                        forceUnitAccess: forceUnitAccess,
                        synchronizes: isWrite && (forceUnitAccess || !writeCache.load(ordering: .relaxed))))
            }
        case 0x08:
            guard command.namespace == 1 else { return .complete(Status.invalidNamespace) }
            let start = UInt64(command[10]) | UInt64(command[11]) << 32
            let count = UInt64(command[12] & 0xFFFF) + 1
            // No data moves, so MDTS does not apply.
            guard start < blocks, count <= blocks - start else { return .complete(Status.lbaOutOfRange) }
            if storage.isReadOnly { return .complete(Status.writeFault) }
            let sector = UInt64(Self.blockSize)
            let range = start * sector..<(start + count) * sector
            let deallocates = command[12] & 1 << 25 != 0 && offersDeallocation.load(ordering: .relaxed)
            return .zeroes(
                Zeroing(
                    range: range,
                    hole: storage.deallocationBlock.flatMap {
                        deallocates ? Self.inward(range, $0, end: blocks * sector) : nil
                    },
                    synchronizes: command[12] & 1 << 30 != 0 || !writeCache.load(ordering: .relaxed)))
        case 0x09:
            guard offersDeallocation.load(ordering: .relaxed) else { return .complete(Status.invalidOpcode) }
            guard command.namespace == 1 else { return .complete(Status.invalidNamespace) }
            // Without AD the command only gives hints, which the controller may ignore (NVM Command Set 1.1, 3.3.3).
            guard command[11] & 1 << 2 != 0 else { return .complete(Status.success) }
            let count = Int(command[10] & 0xFF) + 1
            switch Self.ranges(length: count * 16, prp1: command.prp1, prp2: command.prp2, in: memory) {
            case .failure(let failure):
                return .complete(failure.status)
            case .success(let ranges):
                var list = [UInt8](repeating: 0, count: ranges.count)
                list.withUnsafeMutableBytes { ranges.gather(into: $0) }
                let deallocation = list.withUnsafeBytes {
                    Self.deallocation(list: $0, blocks: blocks, block: storage.deallocationBlock)
                }
                switch deallocation {
                case .failure(let failure):
                    return .complete(failure.status)
                case .success(let ranges) where ranges.isEmpty:
                    return .complete(Status.success)
                case .success(let ranges):
                    return .deallocate(ranges, synchronizes: !writeCache.load(ordering: .relaxed))
                }
            }
        default:
            return .complete(Status.invalidOpcode)
        }
    }

    // Ranges are joined before rounding, so that pieces of a block that make one up free it.
    static func deallocation(list: UnsafeRawBufferPointer, blocks: UInt64, block: UInt64?)
        -> Result<[Range<UInt64>], CommandFailure>
    {
        let sector = UInt64(blockSize)
        var ranges: [Range<UInt64>] = []
        for index in 0..<list.count / 16 {
            let offset = index * 16
            let length = UInt64(UInt32(littleEndian: list.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)))
            let start = UInt64(littleEndian: list.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self))
            guard length > 0 else { continue }
            guard start < blocks, length <= blocks - start else {
                return .failure(CommandFailure(status: Status.lbaOutOfRange))
            }
            ranges.append(start * sector..<(start + length) * sector)
        }
        guard let block else { return .success([]) }
        var joined: [Range<UInt64>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = joined.last, range.lowerBound <= last.upperBound {
                joined[joined.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                joined.append(range)
            }
        }
        return .success(joined.compactMap { inward($0, block, end: blocks * sector) })
    }

    // An end at the namespace's rounds up: a punch past the image's end keeps its size.
    private static func inward(_ range: Range<UInt64>, _ block: UInt64, end: UInt64) -> Range<UInt64>? {
        let lower = (range.lowerBound + block - 1) / block * block
        let upper = range.upperBound == end ? (end + block - 1) / block * block : range.upperBound / block * block
        return lower < upper ? lower..<upper : nil
    }

    // On the queue's pass, on an I/O thread.
    private func start(_ work: Work, _ fetched: Fetched, _ buffer: UnsafeMutableRawBufferPointer) {
        switch work {
        case .complete(let status):
            complete(fetched, status)
        case .flush:
            completeAfterSync(fetched)
        case .transfer(let transfer) where !transfer.isWrite && transfer.forceUnitAccess:
            // A read with FUA reads what is on permanent storage, so a sync comes first.
            synchronize(
                Waiter(generation: fetched.generation, isCommand: true) { [self] result in
                    guard result == .done else { return complete(fetched, Status.internalError) }
                    submit(transfer, fetched)
                })
        case .transfer(let transfer):
            perform(transfer, fetched, buffer)
        case .deallocate(let ranges, let synchronizes):
            deallocate(ranges, synchronizes: synchronizes, fetched, buffer)
        case .zeroes(let zeroing):
            zero(zeroing, fetched, buffer)
        }
    }

    private func submit(_ transfer: Transfer, _ fetched: Fetched) {
        guard pool.submit({ [self] buffer in perform(transfer, fetched, buffer) }) else { return finish(fetched) }
    }

    // A command of an earlier generation never starts: its memory may be the driver's again (ADR-0052).
    private func admit(
        _ range: Range<UInt64>, isWrite: Bool, _ fetched: Fetched, _ buffer: UnsafeMutableRawBufferPointer,
        _ body: @escaping @Sendable (RunningWrites.Admission, UnsafeMutableRawBufferPointer) -> Void
    ) {
        guard isCurrent(fetched.generation) else { return finish(fetched) }
        let resume: RunningWrites.Resume = { [self] admission in
            if case .stale = admission { return finish(fetched) }
            guard pool.submit({ buffer in body(admission, buffer) }) else {
                if case .write(let token) = admission { run(writes.end(token)) }
                return finish(fetched)
            }
        }
        body(writes.admit(range, generation: fetched.generation, isWrite: isWrite, resume: resume), buffer)
    }

    private func perform(_ transfer: Transfer, _ fetched: Fetched, _ buffer: UnsafeMutableRawBufferPointer) {
        admit(transfer.range, isWrite: transfer.isWrite, fetched, buffer) { [self] admission, buffer in
            carryOut(transfer, fetched, admission, buffer)
        }
    }

    // Moves the data through the thread's buffer: the host call never sees guest memory, and guest memory is copied
    // only in the command's generation (ADR-0052).
    private func carryOut(
        _ transfer: Transfer, _ fetched: Fetched, _ admission: RunningWrites.Admission,
        _ buffer: UnsafeMutableRawBufferPointer
    ) {
        switch admission {
        case .read:
            guard case .guest(let ranges) = transfer.source else { return complete(fetched, Status.internalError) }
            let data = UnsafeMutableRawBufferPointer(rebasing: buffer[..<ranges.count])
            switch hostCall("read", transfer.range, { storage.read(into: data, at: transfer.offset) }) {
            case .done:
                guard copy(fetched.generation, { ranges.scatter(from: UnsafeRawBufferPointer(data)) }) else {
                    return finish(fetched)
                }
                complete(fetched, Status.success)
            case .failed(EIO): complete(fetched, Status.unrecoveredReadError)
            case .failed, .full: complete(fetched, Status.internalError)
            }
        case .write(let token):
            guard let result = hostWrite(transfer, fetched, token, buffer) else { return finish(fetched) }
            switch result {
            case .done: wrote(transfer, fetched)
            case .full(let transferred): hold(.write(fetched, transfer.advanced(by: transferred)))
            case .failed(let error): complete(fetched, error == EIO ? Status.writeFault : Status.internalError)
            }
        case .parked:
            break
        case .stale:
            finish(fetched)
        }
    }

    // Nil when a reset made the command stale before the write.
    private func hostWrite(
        _ transfer: Transfer, _ fetched: Fetched, _ token: RunningWrites.Token, _ buffer: UnsafeMutableRawBufferPointer
    ) -> TransferResult? {
        defer { run(writes.end(token)) }
        let result: TransferResult
        switch transfer.source {
        case .guest(let ranges):
            let data = UnsafeMutableRawBufferPointer(rebasing: buffer[..<ranges.count])
            guard copy(fetched.generation, { ranges.gather(into: data) }) else { return nil }
            result = hostCall("write", transfer.range) {
                storage.write(from: UnsafeRawBufferPointer(data), at: transfer.offset)
            }
        case .zeros(let count):
            guard isCurrent(fetched.generation) else { return nil }
            result = hostCall("write", transfer.range) { storeZeros(count, at: transfer.offset) }
        }
        group.changed()
        switch result {
        case .done: written.add(UInt64(transfer.count), ordering: .relaxed)
        case .full(let transferred): written.add(UInt64(transferred), ordering: .relaxed)
        case .failed: break
        }
        return result
    }

    private func storeZeros(_ count: Int, at offset: UInt64) -> TransferResult {
        Self.zeros.withUnsafeBytes { zeros in
            var done = 0
            while done < count {
                let piece = min(count - done, zeros.count)
                switch storage.write(from: UnsafeRawBufferPointer(rebasing: zeros[..<piece]), at: offset + UInt64(done))
                {
                case .done: done += piece
                case .full(let transferred): return .full(transferred: done + transferred)
                case .failed(let error): return .failed(error)
                }
            }
            return .done
        }
    }

    var bytesWritten: UInt64 {
        written.load(ordering: .relaxed)
    }

    private func hostCall<Result>(_ kind: StaticString, _ range: Range<UInt64>, _ call: () -> Result) -> Result {
        hostCalls.add(1, ordering: .relaxed)
        let started = ContinuousClock.now
        let result = call()
        let took = ContinuousClock.now - started
        hostCalls.subtract(1, ordering: .relaxed)
        if took >= Self.slowHostCall {
            let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
            Self.logger.notice(
                "NVMe \(self.serial, privacy: .public): a \(kind, privacy: .public) of \(range.upperBound - range.lowerBound) at \(range.lowerBound) took \(seconds, format: .fixed(precision: 1)) s on the host"
            )
        }
        return result
    }

    // MARK: - Deallocation (ADR-0075)

    // A range the volume cannot punch keeps its data, and the command still succeeds (NVM Command Set 1.1, 3.3.3).
    private func deallocate(
        _ ranges: [Range<UInt64>], synchronizes: Bool, _ fetched: Fetched, _ buffer: UnsafeMutableRawBufferPointer
    ) {
        guard let first = ranges.first, let last = ranges.last else { return complete(fetched, Status.success) }
        admit(first.lowerBound..<last.upperBound, isWrite: true, fetched, buffer) { [self] admission, _ in
            guard case .write(let token) = admission else {
                if case .stale = admission { finish(fetched) }
                return
            }
            let status = punch(ranges, fetched)
            run(writes.end(token))
            switch status {
            case nil: finish(fetched)
            case .some(Status.success) where synchronizes: completeAfterSync(fetched)
            case .some(let status): complete(fetched, status)
            }
        }
    }

    // In order, until one fails; nil once a reset made the command stale.
    private func punch(_ ranges: [Range<UInt64>], _ fetched: Fetched) -> UInt16? {
        for range in ranges {
            switch punch(range, fetched) {
            case nil: return nil
            case .failed?: return Status.internalError
            case .done?, .left?: continue
            }
        }
        return Status.success
    }

    // A range of a command registered as a write; nil once a reset made the command stale.
    private func punch(_ range: Range<UInt64>, _ fetched: Fetched) -> DeallocationResult? {
        guard isCurrent(fetched.generation) else { return nil }
        let result = hostCall("deallocation", range) { storage.deallocate(range) }
        group.changed()
        switch result {
        case .done:
            break
        case .left(let error):
            guard !reportedLeftRanges.exchange(true, ordering: .relaxed) else { break }
            Self.logger.notice(
                "NVMe \(self.serial, privacy: .public) keeps blocks the guest freed: the volume did not punch \(range.upperBound - range.lowerBound) at \(range.lowerBound): \(String(cString: strerror(error)), privacy: .public)"
            )
        case .failed(let error):
            guard !reportedFailedDeallocation.exchange(true, ordering: .relaxed) else { break }
            Self.logger.error(
                "NVMe \(self.serial, privacy: .public) could not punch \(range.upperBound - range.lowerBound) at \(range.lowerBound): \(String(cString: strerror(error)), privacy: .public)"
            )
        }
        return result
    }

    // A punch that does not go through leaves the whole range to be written with zeros.
    private func zero(_ zeroing: Zeroing, _ fetched: Fetched, _ buffer: UnsafeMutableRawBufferPointer) {
        guard let hole = zeroing.hole else { return writeZeros(over: [zeroing.range], zeroing, fetched, buffer) }
        admit(hole, isWrite: true, fetched, buffer) { [self] admission, buffer in
            guard case .write(let token) = admission else {
                if case .stale = admission { finish(fetched) }
                return
            }
            let result = punch(hole, fetched)
            run(writes.end(token))
            switch result {
            case nil:
                finish(fetched)
            case .done?:
                let range = zeroing.range
                let ends = [
                    range.lowerBound..<hole.lowerBound, min(hole.upperBound, range.upperBound)..<range.upperBound,
                ]
                writeZeros(over: ends.filter { !$0.isEmpty }, zeroing, fetched, buffer)
            case .left?, .failed?:
                writeZeros(over: [zeroing.range], zeroing, fetched, buffer)
            }
        }
    }

    // As writes, one after another, the last with the command's sync; with none, the command is done.
    private func writeZeros(
        over ranges: [Range<UInt64>], _ zeroing: Zeroing, _ fetched: Fetched, _ buffer: UnsafeMutableRawBufferPointer
    ) {
        let pieces = ranges.enumerated().map { index, range in
            Transfer(
                isWrite: true, source: .zeros(Int(range.upperBound - range.lowerBound)), offset: range.lowerBound,
                forceUnitAccess: false, synchronizes: zeroing.synchronizes && index == ranges.count - 1)
        }
        guard var first = pieces.first else {
            return zeroing.synchronizes ? completeAfterSync(fetched) : complete(fetched, Status.success)
        }
        first.rest = Array(pieces.dropFirst())
        perform(first, fetched, buffer)
    }

    // Copies guest memory only while the controller is in `generation`. A reset moves the generation on first and
    // then waits for the copies under way, so either the copy sees the new generation or the reset sees the copy.
    private func copy(_ generation: Int, _ body: () -> Void) -> Bool {
        copies.add(1, ordering: .sequentiallyConsistent)
        let isCurrent = self.generation.load(ordering: .sequentiallyConsistent) == generation
        if isCurrent { body() }
        if copies.subtract(1, ordering: .sequentiallyConsistent).newValue == 0,
            copyWaits.load(ordering: .sequentiallyConsistent) > 0
        {
            copied.withLock { copied.broadcast() }
        }
        return isCurrent
    }

    // After the generation moved on.
    private func waitForCopies() {
        copyWaits.add(1, ordering: .sequentiallyConsistent)
        copied.withLock {
            while copies.load(ordering: .sequentiallyConsistent) > 0 {
                copied.wait()
            }
        }
        copyWaits.subtract(1, ordering: .sequentiallyConsistent)
    }

    private func noteTransfersLeftRunning() {
        let running = hostCalls.load(ordering: .relaxed)
        guard running > 0 else { return }
        Self.logger.notice("NVMe \(self.serial, privacy: .public) reset with \(running) host transfers still running")
    }

    private func wrote(_ transfer: Transfer, _ fetched: Fetched) {
        if let next = transfer.next { return submit(next, fetched) }
        guard transfer.synchronizes else { return complete(fetched, Status.success) }
        completeAfterSync(fetched)
    }

    // Once a sync that started after what the command did has moved it to permanent storage.
    private func completeAfterSync(_ fetched: Fetched) {
        synchronize(
            Waiter(generation: fetched.generation, isCommand: true) { [self] result in
                complete(fetched, result == .done ? Status.success : Status.writeFault)
            })
    }

    // Posts the command's completion, which a queue gone with a reset or a deletion drops.
    private func complete(_ fetched: Fetched, _ status: UInt16, result: UInt32 = 0) {
        fetched.queue.completion.post(
            NVMeCompletion(result: result, submission: fetched.queue, identifier: fetched.identifier, status: status))
        if fetched.queue.id != 0 { finish(fetched) }
    }

    private func finish(_ fetched: Fetched) {
        fetched.queue.finish()
        active.subtract(1, ordering: .sequentiallyConsistent)
        if quiesces.load(ordering: .sequentiallyConsistent) > 0 {
            progress.withLock { progress.broadcast() }
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        self.generation.load(ordering: .acquiring) == generation
    }

    // MARK: - Syncs and a full volume

    // A sync that started after every change so far; a full volume holds the waiter until there is room.
    private func synchronize(_ waiter: Waiter) {
        group.synchronize { [self] result in
            guard result == .full else { return waiter.resume(result) }
            hold(.sync([waiter]))
        }
    }

    // After what waits already. What an earlier generation took is dropped: a reset dropped its command.
    private func hold(_ item: Held) {
        let dropped = progress.withLock { () -> Held? in
            let current = generation.load(ordering: .acquiring)
            switch item {
            case .write(let fetched, _) where fetched.generation != current:
                return item
            case .sync(let waiters) where waiters.contains(where: { $0.generation != current }):
                return item
            case .sync(let waiters):
                if case .sync(let waiting)? = held.last {
                    held[held.count - 1] = .sync(waiting + waiters)
                } else {
                    held.append(item)
                }
            case .write:
                held.append(item)
            }
            heldCommands += item.commands
            progress.broadcast()
            markStalled(true)
            scheduleRetry()
            return nil
        }
        switch dropped {
        case .write(let fetched, _)?: complete(fetched, Status.internalError)
        case .sync(let waiters)?:
            for waiter in waiters {
                waiter.resume(.failed(ECANCELED))
            }
        case nil: break
        }
    }

    // With `progress` held. The machine hears of it in order, from one queue.
    private func markStalled(_ stalls: Bool) {
        guard stalls != isStalled else { return }
        isStalled = stalls
        let (stalled, recovered, path) = (self.stalled, self.recovered, storage.path)
        notices.async { stalls ? stalled(path) : recovered() }
    }

    // With `progress` held.
    private func scheduleRetry() {
        guard !isRetryScheduled else { return }
        isRetryScheduled = true
        notices.asyncAfter(deadline: .now() + retryInterval) { [self] in
            guard pool.submit({ [self] buffer in retry(buffer) }) else {
                return progress.withLock { isRetryScheduled = false }
            }
        }
    }

    // In order: the first that still finds no room, or would wait for another write, waits for the next try.
    private func retry(_ buffer: UnsafeMutableRawBufferPointer) {
        while true {
            let taken = progress.withLock { () -> Held? in
                guard !held.isEmpty else {
                    isRetryScheduled = false
                    markStalled(false)
                    return nil
                }
                let item = held.removeFirst()
                heldCommands -= item.commands
                return item
            }
            guard let taken else { return }
            let left: Held?
            switch taken {
            case .write(let fetched, let transfer):
                left = retry(transfer, fetched, buffer)
            case .sync(let waiters):
                switch storage.synchronize() {
                case .full:
                    left = taken
                case let result:
                    left = nil
                    for waiter in waiters {
                        waiter.resume(result)
                    }
                }
            }
            guard let left else { continue }
            let kept = progress.withLock { () -> Bool in
                isRetryScheduled = false
                defer { if !held.isEmpty { scheduleRetry() } }
                let isCurrent: Bool
                switch left {
                case .write(let fetched, _): isCurrent = self.isCurrent(fetched.generation)
                case .sync(let waiters): isCurrent = waiters.allSatisfy { self.isCurrent($0.generation) }
                }
                guard isCurrent else { return false }
                held.insert(left, at: 0)
                heldCommands += left.commands
                // A quiesce that began while the item was out waits for it to be held again.
                progress.broadcast()
                return true
            }
            if !kept {
                switch left {
                case .write(let fetched, _): finish(fetched)
                case .sync(let waiters):
                    for waiter in waiters {
                        waiter.resume(.failed(ECANCELED))
                    }
                }
            }
            return
        }
    }

    // What is left of a held write once tried again: all of it when it would wait for another write, nil once it
    // went through, failed or was dropped.
    private func retry(_ transfer: Transfer, _ fetched: Fetched, _ buffer: UnsafeMutableRawBufferPointer) -> Held? {
        let admission = writes.admit(transfer.range, generation: fetched.generation, isWrite: true, resume: nil)
        if case .parked = admission { return .write(fetched, transfer) }
        guard case .write(let token) = admission, let result = hostWrite(transfer, fetched, token, buffer) else {
            finish(fetched)
            return nil
        }
        switch result {
        case .done:
            wroteHeld(transfer, fetched)
            return nil
        case .full(let transferred):
            return .write(fetched, transfer.advanced(by: transferred))
        case .failed(let error):
            complete(fetched, error == EIO ? Status.writeFault : Status.internalError)
            return nil
        }
    }

    // A held write that went through waits for its sync after what is held, as a sync that starts after it.
    private func wroteHeld(_ transfer: Transfer, _ fetched: Fetched) {
        if let next = transfer.next { return submit(next, fetched) }
        guard transfer.synchronizes else { return complete(fetched, Status.success) }
        hold(
            .sync([
                Waiter(generation: fetched.generation, isCommand: true) { [self] result in
                    complete(fetched, result == .done ? Status.success : Status.writeFault)
                }
            ]))
    }

    // MARK: - Saved state (ADR-0064)

    struct SavedSubmissionQueue: Codable, Equatable, Sendable {
        var id: Int
        var size: Int
        var base: UInt64
        var completion: Int
        var head: Int
        var tail: Int
    }

    // An entry that waits for room, which the driver gets once it frees some.
    struct SavedCompletion: Codable, Equatable, Sendable {
        var result: UInt32
        var submission: Int
        var identifier: UInt16
        var status: UInt16
    }

    struct SavedAllocation: Codable, Equatable, Sendable {
        var submission: Int
        var completion: Int
    }

    struct SavedCompletionQueue: Codable, Equatable, Sendable {
        var id: Int
        var size: Int
        var base: UInt64
        var vector: Int
        var interrupts: Bool
        var positions: NVMeCompletionQueue.Positions
        var held: [SavedCompletion]
    }

    // The registers, the features of the controller's queue set, its queues and the Asynchronous Event Requests the
    // driver left. A quiesced controller has no command under way.
    struct SavedState: Codable, Equatable, Sendable {
        var function: PCIFunction.SavedState
        var blocks: UInt64
        var registers: Registers
        var queueAllocation: SavedAllocation?
        var hasCreatedQueues: Bool
        var coalescing: UInt32
        var vectorConfiguration: [Int: UInt32]
        var eventRequests: [UInt16]
        var writeCache: Bool
        // What Identify told the driver, which the restored controller keeps on any volume (ADR-0075).
        var offersDeallocation: Bool
        var submissionQueues: [SavedSubmissionQueue]
        var completionQueues: [SavedCompletionQueue]
    }

    func capture() -> DeviceState {
        let function = capturedFunction()
        return registers.withLock {
            var registers = state
            // A shutdown under way waits only for commands and a sync, which the quiesce did.
            if registers.status >> 2 & 0b11 == 0b01 { registers.status = registers.status & ~0b1100 | 0b1000 }
            return .nvme(
                SavedState(
                    function: function, blocks: blocks, registers: registers,
                    queueAllocation: features.queueAllocation.map {
                        SavedAllocation(submission: $0.submission, completion: $0.completion)
                    },
                    hasCreatedQueues: features.hasCreatedQueues, coalescing: features.coalescing,
                    vectorConfiguration: features.vectorConfiguration, eventRequests: features.eventRequests,
                    writeCache: writeCache.load(ordering: .relaxed),
                    offersDeallocation: offersDeallocation.load(ordering: .relaxed),
                    submissionQueues: submissionQueues.values.sorted { $0.id < $1.id }.map { queue in
                        let (head, tail) = queue.positions
                        return SavedSubmissionQueue(
                            id: queue.id, size: queue.size, base: queue.base, completion: queue.completion.id,
                            head: head, tail: tail)
                    },
                    completionQueues: completionQueues.values.sorted { $0.id < $1.id }.map { queue in
                        SavedCompletionQueue(
                            id: queue.id, size: queue.size, base: queue.base, vector: queue.vector,
                            interrupts: queue.interrupts, positions: queue.positions,
                            held: queue.heldEntries.map {
                                SavedCompletion(
                                    result: $0.result, submission: $0.submission.id, identifier: $0.identifier,
                                    status: $0.status)
                            })
                    }))
        }
    }

    // As the driver's commands could have made it: queues of the sizes, vectors and memory that creating them checks.
    // The controller stays quiesced until `resume`, which takes the commands rung before the save.
    func restore(_ saved: DeviceState) throws {
        guard case .nvme(let saved) = saved else { throw DeviceState.mismatch("an NVMe controller", saved) }
        let name = "NVMe \(serial)"
        func check(_ condition: Bool, _ problem: String) throws {
            if !condition { throw DeviceState.invalid(name, problem) }
        }
        try check(saved.blocks == blocks, "had a disk of \(saved.blocks) blocks and has one of \(blocks)")
        let allocation = saved.queueAllocation
        try check(
            allocation.map { [$0.submission, $0.completion].allSatisfy((1...Self.queueLimit).contains) } ?? true,
            "has a queue allocation it cannot have")
        try check(saved.eventRequests.count <= Self.eventRequestLimit, "has too many event requests")
        let limits = (
            submission: allocation?.submission ?? Self.queueLimit, completion: allocation?.completion ?? Self.queueLimit
        )
        try check(
            saved.vectorConfiguration.keys.allSatisfy((0..<Self.vectors).contains), "configures a vector it lacks")
        try restoreFunction(saved.function)
        try registers.withLock {
            var completions: [Int: NVMeCompletionQueue] = [:]
            for queue in saved.completionQueues {
                let largest = queue.id == 0 ? 4096 : Self.largestQueue
                try check(
                    (queue.id == 0 || queue.id <= limits.completion) && queue.id >= 0 && completions[queue.id] == nil
                        && (2...largest).contains(queue.size) && (0..<Self.vectors).contains(queue.vector)
                        && (0..<queue.size).contains(queue.positions.head)
                        && (0..<queue.size).contains(queue.positions.tail) && queue.held.count <= Self.heldLimit,
                    "has completion queue \(queue.id) of a shape it cannot have")
                guard
                    let made = makeCompletionQueue(
                        id: queue.id, size: queue.size, base: queue.base, vector: queue.vector,
                        interrupts: queue.interrupts)
                else { throw DeviceState.invalid(name, "has completion queue \(queue.id) outside memory") }
                completions[queue.id] = made
            }
            var submissions: [Int: NVMeSubmissionQueue] = [:]
            for queue in saved.submissionQueues {
                let largest = queue.id == 0 ? 4096 : Self.largestQueue
                try check(
                    (queue.id == 0 || queue.id <= limits.submission) && queue.id >= 0 && submissions[queue.id] == nil
                        && (2...largest).contains(queue.size) && (0..<queue.size).contains(queue.head)
                        && (0..<queue.size).contains(queue.tail) && (queue.id == 0) == (queue.completion == 0),
                    "has submission queue \(queue.id) of a shape it cannot have")
                guard let completion = completions[queue.completion],
                    let entries = queueMemory(queue.base, size: queue.size * 64)
                else { throw DeviceState.invalid(name, "has submission queue \(queue.id) outside memory") }
                let made = NVMeSubmissionQueue(
                    id: queue.id, size: queue.size, generation: generation.load(ordering: .relaxed), base: queue.base,
                    entries: entries, completion: completion, fetching: false)
                made.restore(head: queue.head, tail: queue.tail)
                submissions[queue.id] = made
            }
            for queue in saved.completionQueues {
                let held = try queue.held.map { entry in
                    guard let submission = submissions[entry.submission],
                        submission.completion === completions[queue.id]
                    else { throw DeviceState.invalid(name, "holds a completion of a queue it lacks") }
                    return NVMeCompletion(
                        result: entry.result, submission: submission, identifier: entry.identifier, status: entry.status
                    )
                }
                completions[queue.id]?.restore(queue.positions, held: held)
            }
            let ready = saved.registers.status & 1 != 0
            try check(
                ready == (submissions[0] != nil) && ready == (completions[0] != nil),
                "has admin queues that do not match its ready state")
            state = saved.registers
            features = Features(
                queueAllocation: allocation.map { ($0.submission, $0.completion) },
                hasCreatedQueues: saved.hasCreatedQueues,
                coalescing: saved.coalescing, vectorConfiguration: saved.vectorConfiguration,
                eventRequests: saved.eventRequests)
            writeCache.store(saved.writeCache, ordering: .relaxed)
            offersDeallocation.store(saved.offersDeallocation, ordering: .relaxed)
            submissionQueues = submissions
            completionQueues = completions
            isQuiesced = true
        }
        updatePin()
    }

    // Completions that wait for room on one queue: no more than the driver can have outstanding.
    private static let heldLimit = queueLimit * largestQueue

    // MARK: - Snapshots

    // For a snapshot (ADR-0029): stops taking commands, waits for those taken, and syncs the image.
    func quiesce() -> SyncResult {
        let queues = registers.withLock {
            isQuiesced = true
            return Array(submissionQueues.values)
        }
        for queue in queues {
            _ = queue.setFetching(false)
        }
        // An admin command may be under way; I/O commands count as active from the moment they are taken.
        adminQueue.sync {}
        // A head doorbell rung before the hold may still be posting what waited for room.
        defer { interruptQueue.sync {} }
        let current = generation.load(ordering: .acquiring)
        quiesces.add(1, ordering: .sequentiallyConsistent)
        let isHeld = progress.withLock { () -> Bool in
            while active.load(ordering: .sequentiallyConsistent) > heldCommands, isCurrent(current) {
                progress.wait()
            }
            return !held.isEmpty
        }
        quiesces.subtract(1, ordering: .sequentiallyConsistent)
        guard !isHeld else { return .full }
        switch storage.synchronize() {
        case .done:
            return .done
        case .full:
            hold(.sync([Waiter(generation: current, isCommand: false) { _ in }]))
            return .full
        case .failed(let error):
            return .failed(error)
        }
    }

    // Takes commands again, those rung meanwhile first.
    func resume() {
        let queues = registers.withLock {
            isQuiesced = false
            return Array(submissionQueues.values)
        }
        for queue in queues where queue.setFetching(true) {
            startPass(queue)
        }
    }

    // MARK: - Admin commands

    private func administer(_ command: NVMeCommand, _ fetched: Fetched) {
        guard !command.usesSGLs else { return complete(fetched, Status.invalidField) }
        var result: UInt32 = 0
        let status: UInt16
        switch command.opcode {
        case 0x00:
            return deleteSubmissionQueue(command, fetched)
        case 0x01:
            status = createSubmissionQueue(command)
        case 0x02:
            status = logPage(command)
        case 0x04:
            status = deleteCompletionQueue(command)
        case 0x05:
            status = createCompletionQueue(command)
        case 0x06:
            guard let data = identify(command[10] & 0xFF, namespace: command.namespace) else {
                return complete(fetched, Status.invalidField)
            }
            status = send(data, command)
        case 0x08:
            // Abort is best effort (5.1): the command was not aborted.
            (status, result) = (Status.success, 1)
        case 0x09, 0x0A:
            (status, result) = setOrGetFeature(command, isSet: command.opcode == 0x09)
        case 0x0C:
            let accepted = registers.withLock { () -> Bool in
                guard features.eventRequests.count < Self.eventRequestLimit else { return false }
                features.eventRequests.append(command.identifier)
                return true
            }
            guard !accepted else { return }
            status = Status.eventRequestLimitExceeded
        default:
            status = Status.invalidOpcode
        }
        complete(fetched, status, result: result)
    }

    // Completes once the queue's commands have (5.6).
    private func deleteSubmissionQueue(_ command: NVMeCommand, _ fetched: Fetched) {
        let id = Int(command[10] & 0xFFFF)
        let queue = registers.withLock { id == 0 ? nil : submissionQueues.removeValue(forKey: id) }
        guard let queue else { return complete(fetched, Status.invalidQueueIdentifier) }
        queue.deactivate { [self] in
            queue.completion.discard(from: queue)
            complete(fetched, Status.success)
        }
    }

    private func createSubmissionQueue(_ command: NVMeCommand) -> UInt16 {
        let id = Int(command[10] & 0xFFFF)
        let size = Int(command[10] >> 16) + 1
        let completionID = Int(command[11] >> 16)
        return registers.withLock {
            let allocated = features.queueAllocation?.submission ?? Self.queueLimit
            guard id > 0, id <= allocated, submissionQueues[id] == nil else { return Status.invalidQueueIdentifier }
            guard (2...Self.largestQueue).contains(size) else { return Status.invalidQueueSize }
            guard command[11] & 1 != 0 else { return Status.invalidField }
            // Figure 155 tells an invalid ID from one in range without a queue.
            let completions = features.queueAllocation?.completion ?? Self.queueLimit
            guard completionID != 0, completionID <= completions else { return Status.invalidQueueIdentifier }
            guard let completion = completionQueues[completionID] else { return Status.completionQueueInvalid }
            guard command.prp1 % UInt64(Self.pageSize) == 0 else { return Status.prpOffsetInvalid }
            guard let entries = queueMemory(command.prp1, size: size * 64) else { return Status.invalidField }
            submissionQueues[id] = NVMeSubmissionQueue(
                id: id, size: size, generation: generation.load(ordering: .relaxed), base: command.prp1,
                entries: entries, completion: completion, fetching: !isQuiesced)
            features.hasCreatedQueues = true
            Self.logger.notice(
                "NVMe \(self.serial, privacy: .public) created I/O submission queue \(id) of \(size) on completion queue \(completionID)"
            )
            return Status.success
        }
    }

    private func createCompletionQueue(_ command: NVMeCommand) -> UInt16 {
        let id = Int(command[10] & 0xFFFF)
        let size = Int(command[10] >> 16) + 1
        let vector = Int(command[11] >> 16)
        return registers.withLock {
            let allocated = features.queueAllocation?.completion ?? Self.queueLimit
            guard id > 0, id <= allocated, completionQueues[id] == nil else { return Status.invalidQueueIdentifier }
            guard (2...Self.largestQueue).contains(size) else { return Status.invalidQueueSize }
            guard command[11] & 1 != 0 else { return Status.invalidField }
            guard vector < Self.vectors else { return Status.invalidInterruptVector }
            guard command.prp1 % UInt64(Self.pageSize) == 0 else { return Status.prpOffsetInvalid }
            guard
                let queue = makeCompletionQueue(
                    id: id, size: size, base: command.prp1, vector: vector, interrupts: command[11] & 0b10 != 0)
            else { return Status.invalidField }
            completionQueues[id] = queue
            features.hasCreatedQueues = true
            Self.logger.notice(
                "NVMe \(self.serial, privacy: .public) created I/O completion queue \(id) of \(size) on vector \(vector)"
            )
            return Status.success
        }
    }

    private func deleteCompletionQueue(_ command: NVMeCommand) -> UInt16 {
        let id = Int(command[10] & 0xFFFF)
        return registers.withLock {
            guard id != 0, let queue = completionQueues[id] else { return Status.invalidQueueIdentifier }
            guard !submissionQueues.values.contains(where: { $0.completion === queue }) else {
                return Status.invalidQueueDeletion
            }
            completionQueues[id] = nil
            queue.deactivate()
            return Status.success
        }
    }

    // With `registers` held.
    private func makeCompletionQueue(id: Int, size: Int, base: UInt64, vector: Int, interrupts: Bool)
        -> NVMeCompletionQueue?
    {
        guard queueMemory(base, size: size * 16) != nil else { return nil }
        return NVMeCompletionQueue(
            id: id, size: size, base: base, vector: vector, interrupts: interrupts, memory: memory,
            dispatch: interruptQueue,
            sendMessage: { [weak self] vector in self?.signal(vector: vector) ?? true },
            updatePin: { [weak self] in self?.updatePin() })
    }

    // A queue's memory, page aligned and inside guest RAM.
    private func queueMemory(_ base: UInt64, size: Int) -> UnsafeMutableRawPointer? {
        guard base % UInt64(Self.pageSize) == 0 else { return nil }
        return memory.host(base, count: size)
    }

    private func setOrGetFeature(_ command: NVMeCommand, isSet: Bool) -> (UInt16, UInt32) {
        let value = command[11]
        let feature = command[10] & 0xFF
        return registers.withLock {
            switch feature {
            case 0x06:
                if isSet { writeCache.store(value & 1 != 0, ordering: .relaxed) }
                return (Status.success, writeCache.load(ordering: .relaxed) ? 1 : 0)
            case 0x07:
                if isSet {
                    guard !features.hasCreatedQueues else { return (Status.commandSequenceError, 0) }
                    let submissions = Int(value & 0xFFFF) + 1
                    let completions = Int(value >> 16) + 1
                    guard submissions <= 0xFFFF, completions <= 0xFFFF else { return (Status.invalidField, 0) }
                    if features.queueAllocation == nil {
                        features.queueAllocation = (
                            min(submissions, Self.queueLimit), min(completions, Self.queueLimit)
                        )
                    }
                    Self.logger.notice(
                        "NVMe \(self.serial, privacy: .public) Set Features 07h \(String(value, radix: 16), privacy: .public)"
                    )
                }
                let allocation = features.queueAllocation ?? (Self.queueLimit, Self.queueLimit)
                return (Status.success, UInt32(allocation.completion - 1) << 16 | UInt32(allocation.submission - 1))
            case 0x08:
                // TIME and THR are recommendations (5.21.1.8): natural batching serves, so they are kept, not applied.
                if isSet {
                    features.coalescing = value & 0xFFFF
                    Self.logger.notice(
                        "NVMe \(self.serial, privacy: .public) Set Features 08h \(String(value, radix: 16), privacy: .public)"
                    )
                }
                return (Status.success, features.coalescing)
            case 0x09:
                let vector = Int(value & 0xFFFF)
                guard completionQueues.values.contains(where: { $0.id != 0 && $0.vector == vector }) else {
                    return (Status.invalidField, 0)
                }
                if isSet {
                    features.vectorConfiguration[vector] = value & 0x1_0000
                    Self.logger.notice(
                        "NVMe \(self.serial, privacy: .public) Set Features 09h \(String(value, radix: 16), privacy: .public)"
                    )
                }
                return (Status.success, UInt32(vector) | (features.vectorConfiguration[vector] ?? 0))
            default:
                return (Status.success, 0)
            }
        }
    }

    // The log pages every controller has (5.14.1): no errors, a healthy device, and one firmware slot.
    private func logPage(_ command: NVMeCommand) -> UInt16 {
        guard let page = Self.logPage(UInt8(command[10] & 0xFF)) else { return Status.invalidLogPage }
        let length = ((Int(command[11] & 0xFFFF) << 16 | Int(command[10] >> 16)) + 1) * 4
        let offset = UInt64(command[12]) | UInt64(command[13]) << 32
        guard length <= Self.largestTransfer, offset % 4 == 0, offset <= UInt64(page.count) else {
            return Status.invalidField
        }
        var data = page.dropFirst(Int(offset)).prefix(length)
        data.append(Data(count: length - data.count))
        return send(Data(data), command)
    }

    // Copies `data` into the buffers the command's PRPs name.
    private func send(_ data: Data, _ command: NVMeCommand) -> UInt16 {
        switch Self.ranges(length: data.count, prp1: command.prp1, prp2: command.prp2, in: memory) {
        case .failure(let failure):
            return failure.status
        case .success(let ranges):
            data.withUnsafeBytes { ranges.scatter(from: $0) }
            return Status.success
        }
    }

    // MARK: - PRPs (4.3)

    struct CommandFailure: Error {
        var status: UInt16
    }

    // Ends once the command's pages are covered, so a list that points back at itself ends too.
    static func ranges(length: Int, prp1: UInt64, prp2: UInt64, in memory: GuestMemory)
        -> Result<GuestRanges, CommandFailure>
    {
        let page = UInt64(pageSize)
        var ranges = GuestRanges()
        func add(_ address: UInt64, _ count: Int) -> Bool {
            guard let host = memory.host(address, count: count) else { return false }
            ranges.append(host, count: count)
            return true
        }
        guard prp1 & 0b11 == 0 else { return .failure(CommandFailure(status: Status.prpOffsetInvalid)) }
        let first = min(length, pageSize - Int(prp1 % page))
        guard add(prp1, first) else { return .failure(CommandFailure(status: Status.dataTransferError)) }
        var left = length - first
        guard left > 0 else { return .success(ranges) }
        if left <= pageSize {
            guard prp2 % page == 0 else { return .failure(CommandFailure(status: Status.prpOffsetInvalid)) }
            guard add(prp2, left) else { return .failure(CommandFailure(status: Status.dataTransferError)) }
            return .success(ranges)
        }
        guard prp2 & 0b111 == 0 else { return .failure(CommandFailure(status: Status.prpOffsetInvalid)) }
        var list = prp2
        while left > 0 {
            let slots = (pageSize - Int(list % page)) / 8
            let needed = (left + pageSize - 1) / pageSize
            let chains = needed > slots
            let count = chains ? slots - 1 : needed
            guard let entries = memory.read(list, count: (count + (chains ? 1 : 0)) * 8) else {
                return .failure(CommandFailure(status: Status.dataTransferError))
            }
            for index in 0..<count {
                let entry = UInt64(
                    littleEndian: entries.withUnsafeBytes {
                        $0.loadUnaligned(fromByteOffset: index * 8, as: UInt64.self)
                    })
                guard entry % page == 0 else { return .failure(CommandFailure(status: Status.prpOffsetInvalid)) }
                let part = min(left, pageSize)
                guard add(entry, part) else { return .failure(CommandFailure(status: Status.dataTransferError)) }
                left -= part
            }
            if chains {
                let next = UInt64(
                    littleEndian: entries.withUnsafeBytes {
                        $0.loadUnaligned(fromByteOffset: count * 8, as: UInt64.self)
                    })
                guard next % page == 0 else { return .failure(CommandFailure(status: Status.prpOffsetInvalid)) }
                list = next
            }
        }
        return .success(ranges)
    }

    // MARK: - Identity

    enum Status {
        static let success: UInt16 = 0x00
        static let invalidOpcode: UInt16 = 0x01
        static let invalidField: UInt16 = 0x02
        static let dataTransferError: UInt16 = 0x04
        static let internalError: UInt16 = 0x06
        static let invalidNamespace: UInt16 = 0x0B
        static let commandSequenceError: UInt16 = 0x0C
        static let prpOffsetInvalid: UInt16 = 0x13
        static let lbaOutOfRange: UInt16 = 0x80
        static let completionQueueInvalid: UInt16 = 0x100
        static let invalidQueueIdentifier: UInt16 = 0x101
        static let invalidQueueSize: UInt16 = 0x102
        static let eventRequestLimitExceeded: UInt16 = 0x105
        static let invalidInterruptVector: UInt16 = 0x108
        static let invalidLogPage: UInt16 = 0x109
        static let invalidQueueDeletion: UInt16 = 0x10C
        static let writeFault: UInt16 = 0x280
        static let unrecoveredReadError: UInt16 = 0x281
    }

    private static func logPage(_ identifier: UInt8) -> Data? {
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
            // NUSE equal to NSZE and NSFEAT 0: not thin provisioned, and no write or deallocation granularity.
            put(blocks, at: 0)
            put(blocks, at: 8)
            put(blocks, at: 16)
            // DLFEAT: deallocated blocks read as zeros, and Write Zeroes takes DEAC where they are offered (ADR-0075).
            data[33] = offersDeallocation.load(ordering: .relaxed) ? 0x09 : 0x01
            // One LBA format: 512-byte blocks.
            put(UInt32(9) << 16, at: 128)
        case 0x01:
            // VID and SSVID: the vendors of the ID and SS registers, as NVM Express Base 1.4 asks.
            put(UInt16(truncatingIfNeeded: readConfiguration(at: 0x00, width: 2)), at: 0)
            put(UInt16(truncatingIfNeeded: readConfiguration(at: 0x2C, width: 2)), at: 2)
            put(serial, at: 4, length: 20)
            put("OSMates NVMe", at: 24, length: 40)
            put("1.0", at: 64, length: 8)
            data[72] = 6
            data.replaceSubrange(73..<76, with: DeviceIdentifiers.nvmeIEEE)
            data[77] = 5
            put(UInt32(0x0001_0400), at: 80)
            // An I/O controller: 1.4 reserves 0h.
            data[111] = 1
            data[259] = UInt8(Self.eventRequestLimit - 1)
            // One firmware slot, read only, as log page 03h shows it.
            data[260] = 0b0011
            data[512] = 0x66
            data[513] = 0x44
            put(UInt32(1), at: 516)
            // ONCS: Write Zeroes, and Dataset Management where the volume punches holes (ADR-0075).
            put(UInt16(0b1000 | (offersDeallocation.load(ordering: .relaxed) ? 0b0100 : 0)), at: 520)
            // A volatile write cache, and Flush with the broadcast namespace (6.8): 1.4 rules out 00b in bits 2:1.
            data[525] = 0b111
            // The UUID form of an NQN (NVM Express Base 1.4, 7.9), which needs no domain of OSMates'.
            let qualifiedName = "nqn.2014-08.org.nvmexpress:uuid:" + subsystemUUID.uuidString.lowercased()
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
