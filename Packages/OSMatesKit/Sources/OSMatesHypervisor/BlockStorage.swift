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
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> TransferResult
    func write(from buffer: UnsafeRawBufferPointer, at offset: UInt64) -> TransferResult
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
