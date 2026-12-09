import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// flock(2) locks, which the kernel drops with their holder but which name none, so the holder writes its pid, build and
// machine (ADR-0063, ADR-0093 point 4).
public struct FileBundleLock: BundleLock {
    // A reader holds its shared lock only while it reads, and a holder writes its pid right after it locks.
    static let retry = Duration.seconds(1)

    public init() {}

    public func acquire(at file: URL, holder: WorkerLock) async throws -> any BundleLease {
        let deadline = ContinuousClock.now + Self.retry
        while true {
            let descriptor = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o644)
            if descriptor >= 0 {
                let lease = FileBundleLease(descriptor: descriptor)
                try lease.write(holder, to: file)
                return lease
            }
            let code = errno
            switch code {
            case EWOULDBLOCK where ContinuousClock.now < deadline && !Task.isCancelled:
                try? await Task.sleep(for: .milliseconds(20))
            case EWOULDBLOCK:
                throw BundleLockError.held(await self.holder(at: file))
            case ENOTSUP, EOPNOTSUPP:
                throw BundleLockError.unsupported(file)
            default:
                throw BundleLockError.failed(file, String(cString: strerror(code)))
            }
        }
    }

    // No process holds it, without waiting for a holder's name: a shared lock taken and let go at once.
    public static func isFree(at file: URL) -> Bool {
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_SHLOCK | O_NONBLOCK)
        guard descriptor >= 0 else { return errno == ENOENT }
        release(descriptor)
        return true
    }

    // A child spawned meanwhile shares the open file until its exec closes it, and a close alone would leave the lock
    // held until then; the unlock frees it at once.
    static func release(_ descriptor: Int32) {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    public func holder(at file: URL) async -> WorkerLock? {
        let deadline = ContinuousClock.now + Self.retry
        while true {
            let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_SHLOCK | O_NONBLOCK)
            if descriptor >= 0 {
                Self.release(descriptor)
                return nil
            }
            guard errno == EWOULDBLOCK else { return nil }
            if let data = try? Data(contentsOf: file), !data.isEmpty,
                let lock = try? JSONDecoder().decode(WorkerLock.self, from: data)
            {
                return lock
            }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

// The descriptor, and the lock with it, stays open until the lease goes or the process exits.
final class FileBundleLease: BundleLease {
    private let descriptor: Int32

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        FileBundleLock.release(descriptor)
    }

    func write(_ lock: WorkerLock, to file: URL) throws {
        let data = try JSONEncoder().encode(lock)
        let written = data.withUnsafeBytes { bytes in
            ftruncate(descriptor, 0) == 0 ? pwrite(descriptor, bytes.baseAddress, bytes.count, 0) : -1
        }
        guard written == data.count else {
            throw BundleLockError.failed(file, String(cString: strerror(errno)))
        }
    }
}
