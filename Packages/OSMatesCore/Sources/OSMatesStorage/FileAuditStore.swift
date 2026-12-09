import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The audit trail's folder beside the library: files only their owner reads, written with O_APPEND under UF_APPEND and
// made UF_IMMUTABLE once closed, one write(2) a line, with a barrier at most once a second from a queue of its own
// (ADR-0098 point 5).
public final class FileAuditStore: AuditStore, Sendable {
    public static let defaultFolder = URL.applicationSupportDirectory.appending(
        path: "OSMates/Audit", directoryHint: .isDirectory)
    static let lockName = "lock"
    // The longest line and its hash member, and the `\n` before it.
    static let tailBytes = AuditLine.maximum + AuditLine.tail + 2

    private struct Current {
        var name: String
        var descriptor: Int32
        var offset: UInt64
    }

    private struct State {
        var lock: Int32?
        var current: Current?
        // A duplicate of the current file's descriptor, which only the sync queue uses and closes.
        var syncing: Int32?
        var syncPending = false
    }

    public let folder: URL
    private let syncInterval: Duration
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "com.osmates.OSMates.audit-sync", qos: .utility)

    public init(folder: URL = FileAuditStore.defaultFolder, syncInterval: Duration = .seconds(1)) {
        self.folder = folder
        self.syncInterval = syncInterval
    }

    private func path(_ file: String) -> String {
        folder.appending(path: file).path(percentEncoded: false)
    }

    private static func failure(_ what: String) -> AuditStoreError {
        .failed("\(what): \(String(cString: strerror(errno)))")
    }

    private func makeFolder() throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(folder.path(percentEncoded: false), 0o700) == 0 else {
            throw Self.failure("The audit folder's permissions cannot be set")
        }
    }

    // MARK: - Writing

    public func lock() throws -> Bool {
        if state.withLock({ $0.lock }) != nil { return true }
        try makeFolder()
        let descriptor = open(path(Self.lockName), O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.failure("The audit trail's lock cannot be opened") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            guard code == EWOULDBLOCK else {
                throw AuditStoreError.failed("The audit trail cannot be locked: \(String(cString: strerror(code)))")
            }
            return false
        }
        state.withLock { $0.lock = descriptor }
        return true
    }

    public func begin(_ file: String, first line: Data) throws {
        try? close()
        try makeFolder()
        let descriptor = open(path(file), O_CREAT | O_EXCL | O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.failure("\(file) cannot be created") }
        guard Self.write(line, to: descriptor), fchflags(descriptor, UInt32(UF_APPEND)) == 0 else {
            let error = Self.failure("\(file) cannot be begun")
            Darwin.close(descriptor)
            // O_EXCL made it, so it is this store's own.
            unlink(path(file))
            throw error
        }
        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        state.withLock { state in
            state.current = Current(name: file, descriptor: descriptor, offset: UInt64(line.count))
        }
        queue.sync {
            state.withLock { state in
                state.syncing = duplicate >= 0 ? duplicate : nil
            }
        }
        scheduleSync()
    }

    // A file moved, removed, or written by another process is not appended to.
    public func append(_ line: Data) throws {
        try state.withLock { state in
            guard let current = state.current else { throw AuditStoreError.failed("No file of the trail is open.") }
            var open = stat()
            var named = stat()
            guard fstat(current.descriptor, &open) == 0 else { throw Self.failure("\(current.name) cannot be read") }
            guard lstat(path(current.name), &named) == 0, named.st_dev == open.st_dev, named.st_ino == open.st_ino,
                open.st_nlink > 0
            else { throw AuditStoreError.moved }
            guard UInt64(open.st_size) == current.offset else {
                throw AuditStoreError.changed(by: Int64(open.st_size) - Int64(current.offset))
            }
            guard Self.write(line, to: current.descriptor) else {
                throw Self.failure("\(current.name) cannot be written")
            }
            state.current?.offset += UInt64(line.count)
        }
        scheduleSync()
    }

    private static func write(_ line: Data, to descriptor: Int32) -> Bool {
        line.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) } == line.count
    }

    // F_BARRIERFSYNC keeps the writes in order on APFS without asking the drive to flush; no append waits for it.
    private func scheduleSync() {
        let first = state.withLock { state in
            defer { state.syncPending = true }
            return !state.syncPending
        }
        guard first else { return }
        let (seconds, attoseconds) = syncInterval.components
        queue.asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18) { [self] in
            let descriptor = state.withLock { state in
                state.syncPending = false
                return state.syncing
            }
            if let descriptor {
                _ = fcntl(descriptor, F_BARRIERFSYNC)
            }
        }
    }

    // F_FULLFSYNC on the sync queue, after the writes before it; a volume without it gets fsync(2).
    public func whenDurable(_ body: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            if let descriptor = state.withLock({ $0.syncing }), fcntl(descriptor, F_FULLFSYNC) != 0 {
                guard fsync(descriptor) == 0 else { return }
            }
            body()
        }
    }

    public func close() throws {
        let current = state.withLock { state in
            defer { state.current = nil }
            return state.current
        }
        queue.sync {
            state.withLock { state in
                if let syncing = state.syncing {
                    Darwin.close(syncing)
                }
                state.syncing = nil
            }
        }
        guard let current else { return }
        _ = fcntl(current.descriptor, F_FULLFSYNC)
        let sealed = fchflags(current.descriptor, UInt32(UF_IMMUTABLE)) == 0
        let error = sealed ? nil : Self.failure("\(current.name) cannot be made immutable")
        Darwin.close(current.descriptor)
        if let error { throw error }
    }

    public func unlock() {
        let lock = state.withLock { state in
            defer { state.lock = nil }
            return state.lock
        }
        // A child spawned meanwhile shares the open file until its exec closes it; the unlock frees the lock at once.
        if let lock {
            flock(lock, LOCK_UN)
            Darwin.close(lock)
        }
    }

    public func seal(_ file: String) throws {
        var status = stat()
        guard lstat(path(file), &status) == 0 else { throw Self.failure("\(file) cannot be read") }
        let flags = (status.st_flags & ~UInt32(UF_APPEND)) | UInt32(UF_IMMUTABLE)
        guard status.st_flags != flags else { return }
        guard lchflags(path(file), flags) == 0 else { throw Self.failure("\(file) cannot be made immutable") }
    }

    public func remove(_ file: String) throws {
        guard lchflags(path(file), 0) == 0, unlink(path(file)) == 0 else {
            throw Self.failure("\(file) cannot be removed")
        }
        DurableFile.synchronize(folder)
    }

    // MARK: - Reading

    public func list() throws -> [AuditFileSummary] {
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        return try names.filter { AuditFile.firstSeq(of: $0) != nil }.map(summary)
    }

    private func summary(_ name: String) throws -> AuditFileSummary {
        let handle = try handle(name)
        var status = stat()
        guard fstat(handle.fileDescriptor, &status) == 0 else { throw Self.failure("\(name) cannot be read") }
        let size = UInt64(status.st_size)
        var summary = AuditFileSummary(
            name: name, size: size,
            modified: Date(
                timeIntervalSince1970: TimeInterval(status.st_mtimespec.tv_sec)
                    + TimeInterval(status.st_mtimespec.tv_nsec) / 1e9))
        let head = try handle.read(upToCount: Self.tailBytes) ?? Data()
        if let line = AuditLine.lines(of: head).lines.first, case .success(let parsed) = AuditLine.parse(line) {
            summary.first = parsed.record.seq
        }
        let start = size > UInt64(Self.tailBytes) ? size - UInt64(Self.tailBytes) : 0
        try handle.seek(toOffset: start)
        let tail = try handle.readToEnd() ?? Data()
        let lines = AuditLine.lines(of: tail).lines
        for line in lines.reversed() {
            guard case .success(let parsed) = AuditLine.parse(line) else { continue }
            summary.last = parsed.record.seq
            summary.lastHash = parsed.hash
            summary.lastTime = parsed.record.date
            break
        }
        return summary
    }

    public func fileNames() throws -> [String] {
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            .filter { AuditFile.firstSeq(of: $0) != nil }
    }

    public func read(_ file: String, from offset: UInt64, upTo end: UInt64?) throws -> Data {
        let handle = try handle(file)
        if offset > 0 {
            try handle.seek(toOffset: offset)
        }
        guard let end else { return try handle.readToEnd() ?? Data() }
        guard end > offset else { return Data() }
        return try handle.read(upToCount: Int(end - offset)) ?? Data()
    }

    // A file of the trail, never a link in its place.
    private func handle(_ file: String) throws -> FileHandle {
        let descriptor = open(path(file), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.failure("\(file) cannot be opened") }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}
