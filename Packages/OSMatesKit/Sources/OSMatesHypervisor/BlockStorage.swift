import Darwin
import Foundation
import Synchronization
import os

// The disk image behind an NVMe namespace (ADR-0046). Transfers and syncs block, so they run off the vCPU threads.
protocol BlockStorage: AnyObject, Sendable {
    var size: UInt64 { get }
    // Named when the volume that holds it is full.
    var path: String { get }
    var isReadOnly: Bool { get }
    func read(into ranges: GuestRanges, at offset: UInt64) -> TransferResult
    func write(from ranges: GuestRanges, at offset: UInt64) -> TransferResult
    // Moves what was written to permanent storage.
    func synchronize() -> SyncResult
}

enum TransferResult: Equatable, Sendable {
    case done
    // ENOSPC or EDQUOT, after `transferred` bytes went through.
    case full(transferred: Int)
    case failed(Int32)
}

enum SyncResult: Equatable, Sendable {
    case done
    // ENOSPC or EDQUOT: blocks shared with a clone need room at the sync, not at the write.
    case full
    case failed(Int32)
}

// Ranges of guest memory as the host addresses them, which `preadv` and `pwritev` take as they are.
struct GuestRanges: @unchecked Sendable {
    // Into guest RAM, which stays mapped until every controller is closed, and closing waits for the transfers.
    private(set) var vectors: [iovec]

    init(_ vectors: [iovec] = []) {
        self.vectors = vectors
    }

    var count: Int { vectors.reduce(0) { $0 + $1.iov_len } }
    var isEmpty: Bool { vectors.isEmpty }

    // Joins a range that starts where the last one ends.
    mutating func append(_ base: UnsafeMutableRawPointer, count: Int) {
        if let last = vectors.last, let end = last.iov_base?.advanced(by: last.iov_len), end == base {
            vectors[vectors.count - 1].iov_len += count
        } else {
            vectors.append(iovec(iov_base: base, iov_len: count))
        }
    }

    func dropping(_ count: Int) -> GuestRanges {
        var left = count
        var rest: [iovec] = []
        for vector in vectors {
            if left >= vector.iov_len {
                left -= vector.iov_len
                continue
            }
            rest.append(iovec(iov_base: vector.iov_base?.advanced(by: left), iov_len: vector.iov_len - left))
            left = 0
        }
        return GuestRanges(rest)
    }
}

// Through the host's cache, synchronized with F_FULLFSYNC as VZDiskImageSynchronizationMode.full does.
final class FileBlockStorage: BlockStorage {
    let size: UInt64
    let path: String
    let isReadOnly: Bool
    private let descriptor: Int32
    private let usesFsync = Atomic(false)
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    init(url: URL, readOnly: Bool) throws {
        let descriptor = open(url.path, (readOnly ? O_RDONLY : O_RDWR) | O_CLOEXEC)
        guard descriptor >= 0 else { throw HypervisorError.diskUnavailable(url.path, String(cString: strerror(errno))) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            let reason = String(cString: strerror(errno))
            close(descriptor)
            throw HypervisorError.diskUnavailable(url.path, reason)
        }
        self.descriptor = descriptor
        size = UInt64(max(0, status.st_size))
        path = url.path
        isReadOnly = readOnly
    }

    deinit {
        close(descriptor)
    }

    func read(into ranges: GuestRanges, at offset: UInt64) -> TransferResult {
        transfer(ranges, at: offset) { preadv($0, $1, $2, $3) }
    }

    func write(from ranges: GuestRanges, at offset: UInt64) -> TransferResult {
        guard !isReadOnly else { return .failed(EBADF) }
        return transfer(ranges, at: offset) { pwritev($0, $1, $2, $3) }
    }

    private func transfer(
        _ ranges: GuestRanges, at offset: UInt64, _ call: (Int32, UnsafePointer<iovec>, Int32, off_t) -> Int
    ) -> TransferResult {
        var ranges = ranges
        var offset = offset
        var transferred = 0
        while !ranges.isEmpty {
            let result = ranges.vectors.withUnsafeBufferPointer { vectors -> Int in
                guard let base = vectors.baseAddress else { return 0 }
                return call(descriptor, base, Int32(min(vectors.count, Int(IOV_MAX))), off_t(offset))
            }
            if result < 0 {
                let error = errno
                if error == EINTR { continue }
                return Self.isFull(error) ? .full(transferred: transferred) : .failed(error)
            }
            // The image ends before the range, which the namespace's size rules out unless the file shrank.
            guard result > 0 else { return .failed(EIO) }
            ranges = ranges.dropping(result)
            offset += UInt64(result)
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

// Group commit: one sync serves every waiter that arrived before it started.
final class SynchronizationGroup: Sendable {
    typealias Waiter = @Sendable (SyncResult) -> Void

    private let storage: any BlockStorage
    private let queue: DispatchQueue
    private let state = Mutex<(running: Bool, waiting: [Waiter])>((false, []))

    init(storage: any BlockStorage, label: String) {
        self.storage = storage
        queue = DispatchQueue(label: label)
    }

    func synchronize(_ waiter: @escaping Waiter) {
        let starts = state.withLock { state in
            state.waiting.append(waiter)
            defer { state.running = true }
            return !state.running
        }
        if starts { queue.async { self.run() } }
    }

    var waiting: Int {
        state.withLock { $0.waiting.count }
    }

    // Returns once no sync runs.
    func drain() {
        queue.sync {}
    }

    private func run() {
        while true {
            let waiters = state.withLock { state -> [Waiter] in
                defer { state.waiting = [] }
                if state.waiting.isEmpty { state.running = false }
                return state.waiting
            }
            guard !waiters.isEmpty else { return }
            let result = storage.synchronize()
            for waiter in waiters {
                waiter(result)
            }
        }
    }
}
