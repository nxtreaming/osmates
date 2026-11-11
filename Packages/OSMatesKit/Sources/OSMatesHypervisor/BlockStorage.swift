import Darwin
import Foundation
import Synchronization
import os

// The disk image behind an NVMe namespace (ADR-0046). Transfers and syncs block, so they run off the vCPU threads. They
// take host buffers, never guest memory, so a transfer the host holds up leaves the guest's memory alone (ADR-0052).
protocol BlockStorage: AnyObject, Sendable {
    var size: UInt64 { get }
    // Named when the volume that holds it is full.
    var path: String { get }
    var isReadOnly: Bool { get }
    // The volume's block when the image can give blocks back to it; nil for a read-only image or a volume without holes.
    var deallocationBlock: UInt64? { get }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> TransferResult
    func write(from buffer: UnsafeRawBufferPointer, at offset: UInt64) -> TransferResult
    // Makes `range`, whole blocks of `deallocationBlock` or an end past the image's, a hole that reads as zeros.
    func deallocate(_ range: Range<UInt64>) -> DeallocationResult
    // Moves what was written to permanent storage.
    func synchronize() -> SyncResult
    // Lets go of the image; nothing reads, writes or syncs it after.
    func close()
}

enum TransferResult: Equatable, Sendable {
    case done
    // ENOSPC or EDQUOT, after `transferred` bytes went through.
    case full(transferred: Int)
    case failed(Int32)
}

enum DeallocationResult: Equatable, Sendable {
    case done
    // The volume did not punch the range, which keeps its data.
    case left(Int32)
    case failed(Int32)

    init(punchError error: Int32) {
        self = [ENOTSUP, ENOTTY, EINVAL, ENOSPC, EDQUOT].contains(error) ? .left(error) : .failed(error)
    }
}

enum SyncResult: Equatable, Sendable {
    case done
    // ENOSPC or EDQUOT: blocks shared with a clone need room at the sync, not at the write.
    case full
    case failed(Int32)
}

// Through the host's cache, synchronized with F_FULLFSYNC as VZDiskImageSynchronizationMode.full does.
final class FileBlockStorage: BlockStorage {
    let size: UInt64
    let path: String
    let isReadOnly: Bool
    let deallocationBlock: UInt64?
    private let descriptor: Int32
    private let usesFsync = Atomic(false)
    private let isClosed = Atomic(false)
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    init(url: URL, readOnly: Bool) throws {
        let descriptor = open(url.path, (readOnly ? O_RDONLY : O_RDWR) | O_CLOEXEC)
        guard descriptor >= 0 else { throw HypervisorError.diskUnavailable(url.path, String(cString: strerror(errno))) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(descriptor)
            throw HypervisorError.diskUnavailable(url.path, reason)
        }
        self.descriptor = descriptor
        size = UInt64(max(0, status.st_size))
        path = url.path
        isReadOnly = readOnly
        deallocationBlock = readOnly ? nil : Self.deallocationBlock(of: descriptor)
        if !readOnly, deallocationBlock == nil {
            Self.logger.notice(
                "The file system of \(url.path, privacy: .public) cannot punch holes; the guest's TRIM frees no space")
        }
    }

    private static func deallocationBlock(of descriptor: Int32) -> UInt64? {
        var volume = Darwin.statfs()
        guard punchesHoles(descriptor), fstatfs(descriptor, &volume) == 0, volume.f_bsize > 0,
            volume.f_bsize % 512 == 0
        else { return nil }
        return UInt64(volume.f_bsize)
    }

    // VOL_CAP_INT_PUNCHHOLE in the volume's interface capabilities, which count only where `valid` has them too.
    // getattrlist(2) packs the length, then the capabilities.
    private static func punchesHoles(_ descriptor: Int32) -> Bool {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        let offset = MemoryLayout<UInt32>.size
        let size = offset + MemoryLayout<vol_capabilities_attr_t>.size
        return withUnsafeTemporaryAllocation(byteCount: size, alignment: 8) { buffer in
            guard let start = buffer.baseAddress, fgetattrlist(descriptor, &request, start, size, 0) == 0 else {
                return false
            }
            let volume = start.loadUnaligned(fromByteOffset: offset, as: vol_capabilities_attr_t.self)
            let interfaces = { (set: vol_capabilities_set_t) in
                withUnsafeBytes(of: set) {
                    $0.load(
                        fromByteOffset: Int(VOL_CAPABILITIES_INTERFACES) * MemoryLayout<UInt32>.size, as: UInt32.self)
                }
            }
            return interfaces(volume.capabilities) & interfaces(volume.valid) & UInt32(VOL_CAP_INT_PUNCHHOLE) != 0
        }
    }

    // 0, or the error of F_PUNCHHOLE.
    private static func punch(_ descriptor: Int32, _ range: Range<UInt64>) -> Int32 {
        var hole = fpunchhole_t(
            fp_flags: 0, reserved: 0, fp_offset: off_t(range.lowerBound),
            fp_length: off_t(range.upperBound - range.lowerBound))
        while fcntl(descriptor, F_PUNCHHOLE, &hole) == -1 {
            let error = errno
            if error != EINTR { return error }
        }
        return 0
    }

    deinit {
        close()
    }

    func close() {
        guard !isClosed.exchange(true, ordering: .relaxed) else { return }
        Darwin.close(descriptor)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> TransferResult {
        guard let base = buffer.baseAddress else { return .done }
        return transfer(buffer.count, at: offset) { done, offset in
            pread(descriptor, base.advanced(by: done), buffer.count - done, offset)
        }
    }

    func write(from buffer: UnsafeRawBufferPointer, at offset: UInt64) -> TransferResult {
        guard !isReadOnly else { return .failed(EBADF) }
        guard let base = buffer.baseAddress else { return .done }
        return transfer(buffer.count, at: offset) { done, offset in
            pwrite(descriptor, base.advanced(by: done), buffer.count - done, offset)
        }
    }

    func deallocate(_ range: Range<UInt64>) -> DeallocationResult {
        guard deallocationBlock != nil else { return .left(ENOTSUP) }
        switch Self.punch(descriptor, range) {
        case 0: return .done
        case let error: return DeallocationResult(punchError: error)
        }
    }

    // `call` moves what is left after `done` bytes, at `offset`.
    private func transfer(_ count: Int, at offset: UInt64, _ call: (Int, off_t) -> Int) -> TransferResult {
        var transferred = 0
        while transferred < count {
            let result = call(transferred, off_t(offset + UInt64(transferred)))
            if result < 0 {
                let error = errno
                if error == EINTR { continue }
                return Self.isFull(error) ? .full(transferred: transferred) : .failed(error)
            }
            // The image ends before the range, which the namespace's size rules out unless the file shrank.
            guard result > 0 else { return .failed(EIO) }
            transferred += result
        }
        return .done
    }

    func synchronize() -> SyncResult {
        guard !isReadOnly else { return .done }
        while !usesFsync.load(ordering: .relaxed) {
            if fcntl(descriptor, F_FULLFSYNC) != -1 { return .done }
            let error = errno
            if error == EINTR { continue }
            // What a file system without F_FULLFSYNC answers; fcntl(2) names those that have it.
            guard error == ENOTSUP || error == ENOTTY else { return Self.result(error) }
            if !usesFsync.exchange(true, ordering: .relaxed) {
                Self.logger.notice(
                    "The file system of \(self.path, privacy: .public) has no F_FULLFSYNC; flushes use fsync")
            }
        }
        while fsync(descriptor) != 0 {
            let error = errno
            if error != EINTR { return Self.result(error) }
        }
        return .done
    }

    private static func isFull(_ error: Int32) -> Bool {
        error == ENOSPC || error == EDQUOT
    }

    private static func result(_ error: Int32) -> SyncResult {
        isFull(error) ? .full : .failed(error)
    }
}

// Group commit: a waiter needs a sync that started after every change that returned before it came (ADR-0046).
final class SynchronizationGroup: Sendable {
    typealias Waiter = @Sendable (SyncResult) -> Void

    private struct State {
        var running = false
        var waiting: [Waiter] = []
        // Waiters the sync under way serves, which nothing changed since it started.
        var joined: [Waiter] = []
        // The count of changes when the sync under way started, and when the last one that went through did.
        var current: UInt64?
        var synced: UInt64?
        var tally = Tally()
    }

    // The minute's syncs, for the line that reports the slow ones.
    private struct Tally {
        var since: Duration?
        var syncs = 0
        var slow = 0
        var longest = Duration.zero
        var served = 0
    }

    static let slowSync = Duration.seconds(1)
    static let tallyInterval = Duration.seconds(60)

    private let storage: any BlockStorage
    private let queue: DispatchQueue
    private let name: String
    private let changes = Atomic<UInt64>(0)
    private let state = Mutex(State())
    private let now: @Sendable () -> Duration
    private let notice: @Sendable (String) -> Void
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    init(
        storage: any BlockStorage, label: String, name: String = "",
        now: (@Sendable () -> Duration)? = nil, notice: (@Sendable (String) -> Void)? = nil
    ) {
        self.storage = storage
        self.name = name
        queue = DispatchQueue(label: label)
        self.now = now ?? { .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))) }
        self.notice = notice ?? { Self.logger.notice("\($0, privacy: .public)") }
    }

    // After a host call that may have changed the image returned, whatever it returned.
    func changed() {
        changes.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }

    func synchronize(_ waiter: @escaping Waiter) {
        enum Action {
            case answer, start, wait
        }
        let action = state.withLock { state -> Action in
            let seen = changes.load(ordering: .sequentiallyConsistent)
            if state.synced == seen {
                state.tally.served += 1
                return .answer
            }
            if state.current == seen {
                state.tally.served += 1
                state.joined.append(waiter)
                return .wait
            }
            state.waiting.append(waiter)
            defer { state.running = true }
            return state.running ? .wait : .start
        }
        switch action {
        case .answer: waiter(.done)
        case .start: queue.async { self.run() }
        case .wait: break
        }
    }

    // Waiters for the next sync.
    var waiting: Int {
        state.withLock { $0.waiting.count }
    }

    // Returns once no sync runs.
    func drain() {
        queue.sync {}
    }

    // Returns once no sync runs, and reports the slow syncs counted since the last line.
    func close() {
        drain()
        let line = state.withLock { state -> String? in
            defer { state.tally = Tally() }
            return report(state.tally, until: now())
        }
        if let line { notice(line) }
    }

    private func run() {
        while true {
            let next = state.withLock { state -> (waiters: [Waiter], start: UInt64)? in
                guard !state.waiting.isEmpty else {
                    state.running = false
                    return nil
                }
                defer { state.waiting = [] }
                let start = changes.load(ordering: .sequentiallyConsistent)
                state.current = start
                return (state.waiting, start)
            }
            guard let next else { return }
            let started = now()
            let result = storage.synchronize()
            let took = now() - started
            let (joined, line) = state.withLock { state -> ([Waiter], String?) in
                if result == .done { state.synced = next.start }
                state.current = nil
                defer { state.joined = [] }
                return (state.joined, count(took, at: started + took, in: &state.tally))
            }
            if let line { notice(line) }
            for waiter in next.waiters + joined {
                waiter(result)
            }
        }
    }

    // A sync ending a minute or more after the first one counted reports them and starts the next count.
    private func count(_ took: Duration, at end: Duration, in tally: inout Tally) -> String? {
        var line: String?
        if let since = tally.since, end - since >= Self.tallyInterval {
            line = report(tally, until: end)
            tally = Tally()
        }
        if tally.since == nil { tally.since = end }
        tally.syncs += 1
        if took >= Self.slowSync { tally.slow += 1 }
        tally.longest = max(tally.longest, took)
        return line
    }

    private func report(_ tally: Tally, until end: Duration) -> String? {
        guard let since = tally.since, tally.slow > 0 else { return nil }
        let longest = Double(tally.longest.components.seconds) + Double(tally.longest.components.attoseconds) / 1e18
        let seconds = Int((end - since).components.seconds)
        return "NVMe \(name): \(tally.slow) of \(tally.syncs) syncs of the image took 1 s or more in \(seconds) s, "
            + "the longest \(String(format: "%.1f", longest)) s; \(tally.served) waiters needed no sync of their own"
    }
}
