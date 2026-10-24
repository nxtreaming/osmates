import Foundation
import Synchronization

// One 64-byte submission queue entry, copied out of guest memory (NVMe 1.4, 4.2).
struct NVMeCommand: Sendable {
    private let words: SIMD16<UInt32>

    init(_ words: SIMD16<UInt32>) {
        self.words = words
    }

    subscript(_ index: Int) -> UInt32 { UInt32(littleEndian: words[index]) }

    var opcode: UInt8 { UInt8(truncatingIfNeeded: self[0]) }
    var identifier: UInt16 { UInt16(truncatingIfNeeded: self[0] >> 16) }
    // PSDT: anything but PRPs, which the controller does not offer.
    var usesSGLs: Bool { self[0] >> 14 & 0b11 != 0 }
    var namespace: UInt32 { self[1] }
    var prp1: UInt64 { UInt64(self[6]) | UInt64(self[7]) << 32 }
    var prp2: UInt64 { UInt64(self[8]) | UInt64(self[9]) << 32 }
}

// A submission queue in guest memory (4.1).
final class NVMeSubmissionQueue: @unchecked Sendable {
    // The variables are guarded by `lock`. `head` changes under it and is read without it, for the completions' SQHD.
    let id: Int
    let size: Int
    // The controller's generation when the queue was created: its commands belong to it.
    let generation: Int
    let completion: NVMeCompletionQueue
    let base: UInt64
    private let entries: UnsafeMutableRawPointer
    private let lock = NSLock()
    private let headIndex = Atomic(0)
    private var tail = 0
    private var isActive = true
    private var isFetching: Bool
    private var isScheduled = false
    private var outstanding = 0
    private var deletion: (@Sendable () -> Void)?

    // `entries` is the host address of `size` entries at `base`, all inside guest memory.
    init(
        id: Int, size: Int, generation: Int, base: UInt64, entries: UnsafeMutableRawPointer,
        completion: NVMeCompletionQueue, fetching: Bool
    ) {
        self.id = id
        self.size = size
        self.generation = generation
        self.base = base
        self.entries = entries
        self.completion = completion
        isFetching = fetching
    }

    var positions: (head: Int, tail: Int) {
        lock.withLock { (head, tail) }
    }

    func restore(head: Int, tail: Int) {
        lock.withLock {
            headIndex.store(head, ordering: .relaxed)
            self.tail = tail
        }
    }

    var head: Int { headIndex.load(ordering: .relaxed) }

    // Stores a tail the driver wrote; true when a pass has to start. A tail outside the queue changes nothing.
    func ring(_ value: Int) -> Bool {
        lock.withLock {
            guard isActive, value < size else { return false }
            tail = value
            return startsPass()
        }
    }

    // With `lock` held.
    private func startsPass() -> Bool {
        guard isFetching, !isScheduled, head != tail else { return false }
        isScheduled = true
        return true
    }

    // `take` runs with the lock held, so nothing reads guest memory for this queue once `deactivate` returns.
    func next<Result>(counting: Bool, _ take: (NVMeCommand) -> Result) -> (taken: Result, continues: Bool)? {
        lock.withLock {
            guard isActive, isFetching, head != tail else {
                isScheduled = false
                return nil
            }
            let index = head
            let command = NVMeCommand(entries.advanced(by: index * 64).loadUnaligned(as: SIMD16<UInt32>.self))
            headIndex.store((index + 1) % size, ordering: .relaxed)
            if counting { outstanding += 1 }
            let continues = head != tail
            if !continues { isScheduled = false }
            return (take(command), continues)
        }
    }

    func endPass() {
        lock.withLock { isScheduled = false }
    }

    // Stops or resumes taking commands; true when a pass has to start.
    func setFetching(_ fetching: Bool) -> Bool {
        lock.withLock {
            isFetching = fetching
            return startsPass()
        }
    }

    // For a command `next(counting: true)` took.
    func finish() {
        let deleted = lock.withLock { () -> (@Sendable () -> Void)? in
            outstanding -= 1
            guard outstanding == 0, let deleted = deletion else { return nil }
            deletion = nil
            return deleted
        }
        deleted?()
    }

    // Takes no more commands. `deleted` runs once the counted ones have completed.
    func deactivate(then deleted: (@Sendable () -> Void)? = nil) {
        let now = lock.withLock { () -> (@Sendable () -> Void)? in
            isActive = false
            guard outstanding > 0 else { return deleted }
            deletion = deleted
            return nil
        }
        now?()
    }
}

// A completion queue entry before it is posted (4.6). Its SQHD is read when it is.
struct NVMeCompletion: Sendable {
    var result: UInt32
    var submission: NVMeSubmissionQueue
    var identifier: UInt16
    var status: UInt16
}

// A completion queue in guest memory (4.6), which sends its interrupts as ADR-0046 point 6 says.
final class NVMeCompletionQueue: @unchecked Sendable {
    // The variables are guarded by `lock`.
    let id: Int
    let size: Int
    let vector: Int
    let interrupts: Bool
    let dispatch: DispatchQueue
    private let memory: GuestMemory
    let base: UInt64
    // Sends the vector's message, false when MSI-X is off; then the pin follows.
    private let sendMessage: @Sendable (Int) -> Bool
    private let updatePin: @Sendable () -> Void
    private let lock = NSLock()
    private var head = 0
    private var tail = 0
    private var phase = true
    private var held: [NVMeCompletion] = []
    private var isActive = true
    private var isSignalling = false
    private var postedWhileSignalling = false
    // A message went out and the driver has not written the head doorbell since.
    private var awaitsHead = false

    // `base` holds `size` entries, all inside `memory`.
    init(
        id: Int, size: Int, base: UInt64, vector: Int, interrupts: Bool, memory: GuestMemory, dispatch: DispatchQueue,
        sendMessage: @escaping @Sendable (Int) -> Bool, updatePin: @escaping @Sendable () -> Void
    ) {
        self.id = id
        self.size = size
        self.base = base
        self.vector = vector
        self.interrupts = interrupts
        self.memory = memory
        self.dispatch = dispatch
        self.sendMessage = sendMessage
        self.updatePin = updatePin
    }

    struct Positions: Codable, Equatable, Sendable {
        var head: Int
        var tail: Int
        var phase: Bool
        var awaitsHead: Bool
    }

    var positions: Positions {
        lock.withLock { Positions(head: head, tail: tail, phase: phase, awaitsHead: awaitsHead) }
    }

    var heldEntries: [NVMeCompletion] {
        lock.withLock { held }
    }

    func restore(_ positions: Positions, held: [NVMeCompletion]) {
        lock.withLock {
            head = positions.head
            tail = positions.tail
            phase = positions.phase
            awaitsHead = positions.awaitsHead
            self.held = held
        }
    }

    // Whether the pin has a reason to be raised for this queue.
    var hasEntries: Bool {
        lock.withLock { isActive && interrupts && head != tail }
    }

    // Nothing is posted once the queue is gone.
    func post(_ entry: NVMeCompletion) {
        let signals = lock.withLock { () -> Bool in
            guard isActive else { return false }
            guard held.isEmpty, !isFull else {
                held.append(entry)
                return false
            }
            write(entry)
            return startsSignal(urgent: entry.status != 0)
        }
        if signals { signal() }
    }

    // The driver took the entries up to the head it wrote; a head beyond the posted entries changes nothing.
    func release(head value: Int) -> (postsHeld: Bool, signals: Bool) {
        lock.withLock {
            guard isActive, value < size,
                (value - head + size) % size <= (tail - head + size) % size
            else { return (false, false) }
            head = value
            awaitsHead = false
            return (!held.isEmpty, head != tail && startsSignal(urgent: false))
        }
    }

    func postHeld() {
        let signals = lock.withLock { () -> Bool in
            guard isActive else { return false }
            var wrote = false
            while !held.isEmpty, !isFull {
                write(held.removeFirst())
                wrote = true
            }
            return wrote && startsSignal(urgent: false)
        }
        if signals { signal() }
    }

    // The entries of a deleted submission queue that never got room are aborted with it (5.6).
    func discard(from submission: NVMeSubmissionQueue) {
        lock.withLock { held.removeAll { $0.submission === submission } }
    }

    func deactivate() {
        lock.withLock {
            isActive = false
            held = []
        }
    }

    // With `lock` held.
    private var isFull: Bool { (tail + 1) % size == head }

    // With `lock` held: Dwords 0 to 2, then the one with the phase tag, which tells the driver the entry is new.
    private func write(_ entry: NVMeCompletion) {
        let address = base + UInt64(tail * 16)
        memory.store(entry.result, at: address)
        memory.store(UInt32(0), at: address + 4)
        memory.store(UInt32(entry.submission.head) | UInt32(entry.submission.id) << 16, at: address + 8)
        atomicMemoryFence(ordering: .releasing)
        memory.store(
            UInt32(entry.identifier) | (phase ? 1 << 16 : 0) | UInt32(entry.status) << 17, at: address + 12)
        tail += 1
        if tail == size {
            tail = 0
            phase.toggle()
        }
    }

    // With `lock` held. The Admin queue's interrupts and those for errors are never delayed (7.5, 5.21.1.8).
    private func startsSignal(urgent: Bool) -> Bool {
        guard interrupts else { return false }
        if id != 0, awaitsHead, !urgent { return false }
        awaitsHead = true
        guard !isSignalling else {
            postedWhileSignalling = true
            return false
        }
        isSignalling = true
        return true
    }

    // For whoever `startsSignal` chose, until no entry came during the last send.
    func signal() {
        while lock.withLock({ isActive }) {
            if !sendMessage(vector) { updatePin() }
            let again = lock.withLock { () -> Bool in
                guard postedWhileSignalling, isActive else {
                    isSignalling = false
                    return false
                }
                postedWhileSignalling = false
                return true
            }
            guard again else { return }
        }
        lock.withLock { isSignalling = false }
    }
}
