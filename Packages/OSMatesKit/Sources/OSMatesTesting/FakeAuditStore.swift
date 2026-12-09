import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The trail's folder in memory, with the flags its files would have, and failures, moves, changes and reads that wait
// on demand. What waits for the drive runs at once.
public final class FakeAuditStore: AuditStore, Sendable {
    public enum Flag: Sendable, Equatable {
        case appendOnly, immutable
    }

    public struct File: Sendable, Equatable {
        public var data: Data
        public var flag: Flag?
    }

    private struct State {
        var files: [String: File] = [:]
        var current: String?
        var offset = 0
        var locked = false
        var heldElsewhere = false
        var failure: String?
        var readFailure: String?
        var removalFailure: String?
        var moved = false
        var waitingReads = 0
        var bytesRead: [String: Int] = [:]
        var listings = 0
    }

    private let state = Mutex(State())
    private let reads = BlockingGate()
    private let waitingReadCount = CountWatch()

    public init(files: [String: Data] = [:]) {
        state.withLock { state in
            state.files = files.mapValues { File(data: $0, flag: .immutable) }
        }
    }

    // MARK: - What a test sets

    public func holdElsewhere(_ held: Bool) {
        state.withLock { $0.heldElsewhere = held }
    }

    // Every write fails with this reason, as on a full volume; nil writes again.
    public func fail(_ reason: String?) {
        state.withLock { $0.failure = reason }
    }

    // Reading a file fails with this reason; nil reads again.
    public func failReads(_ reason: String?) {
        state.withLock { $0.readFailure = reason }
    }

    // Removing a file fails with this reason, as for a file with a flag only root clears; nil removes again.
    public func failRemovals(_ reason: String?) {
        state.withLock { $0.removalFailure = reason }
    }

    // The file being written is renamed away.
    public func moveCurrent() {
        state.withLock { state in
            guard let current = state.current, let file = state.files.removeValue(forKey: current) else { return }
            state.files["moved-" + current] = file
            state.moved = true
        }
    }

    // Another process writes to the file being written.
    public func appendElsewhere(_ data: Data) {
        state.withLock { state in
            guard let current = state.current else { return }
            state.files[current]?.data.append(data)
        }
    }

    public func setData(_ data: Data, of name: String) {
        state.withLock { $0.files[name, default: File(data: Data(), flag: .immutable)].data = data }
    }

    // Reads wait until `releaseReads`, as a long verify does.
    public func holdReads() {
        reads.hold()
    }

    public func releaseReads() {
        reads.release()
    }

    // Reads wait while `body` runs, and are released however it ends.
    public func withReadsHeld<Value>(_ body: () async throws -> Value) async rethrows -> Value {
        holdReads()
        defer { releaseReads() }
        return try await body()
    }

    public var waitingReads: Int {
        state.withLock { $0.waitingReads }
    }

    // Returns once a read waits for the release, as it comes: false only when the test's time limit or its cancel ended
    // the wait.
    public func untilAReadWaits() async -> Bool {
        await waitingReadCount.until { $0 > 0 }
    }

    // How many bytes reads took of each file since the last reset, and how often `list` opened every file.
    public var bytesRead: [String: Int] {
        state.withLock { $0.bytesRead }
    }

    public var listings: Int {
        state.withLock { $0.listings }
    }

    public func resetReads() {
        state.withLock { state in
            state.bytesRead = [:]
            state.listings = 0
        }
    }

    // MARK: - What a test reads

    public var files: [String: File] {
        state.withLock { $0.files }
    }

    // The trail's files in seq order, without one moved away.
    public var names: [String] {
        AuditFile.ordered(files.keys.filter { AuditFile.firstSeq(of: $0) != nil })
    }

    public var current: String? {
        state.withLock { $0.current }
    }

    public var isLocked: Bool {
        state.withLock { $0.locked }
    }

    // Every line of every file, in seq order.
    public var records: [AuditRecord] {
        names.flatMap { name in
            AuditLine.lines(of: files[name]?.data ?? Data()).lines.compactMap { line in
                if case .success(let parsed) = AuditLine.parse(line) { parsed.record } else { nil }
            }
        }
    }

    public var auditFiles: [AuditFile] {
        names.map { AuditFile(name: $0, data: files[$0]?.data ?? Data()) }
    }

    // MARK: - AuditStore

    public func list() throws -> [AuditFileSummary] {
        try state.withLock { state in
            if let failure = state.failure { throw AuditStoreError.failed(failure) }
            state.listings += 1
            // Its first record and its last, as the store reads a file's head and tail, not every line.
            return state.files.filter { AuditFile.firstSeq(of: $0.key) != nil }.map { name, file in
                let lines = AuditLine.lines(of: file.data).lines
                let parsed = { (line: Data) -> AuditParsedLine? in
                    if case .success(let parsed) = AuditLine.parse(line) { parsed } else { nil }
                }
                let first = lines.lazy.compactMap(parsed).first
                let last = lines.reversed().lazy.compactMap(parsed).first
                return AuditFileSummary(
                    name: name, size: UInt64(file.data.count), first: first?.record.seq, last: last?.record.seq,
                    lastHash: last?.hash, lastTime: last?.record.date)
            }
        }
    }

    public func fileNames() throws -> [String] {
        try state.withLock { state in
            if let failure = state.readFailure { throw AuditStoreError.failed(failure) }
            return state.files.keys.filter { AuditFile.firstSeq(of: $0) != nil }
        }
    }

    public func read(_ file: String, from offset: UInt64, upTo end: UInt64?) throws -> Data {
        state.withLock { state in
            state.waitingReads += 1
            waitingReadCount.set(state.waitingReads)
        }
        let released = reads.pass()
        return try state.withLock { state in
            state.waitingReads -= 1
            waitingReadCount.set(state.waitingReads)
            guard released else { throw AuditStoreError.failed(HeldPastLimit(call: "A read of \(file)").description) }
            if let failure = state.readFailure { throw AuditStoreError.failed(failure) }
            guard let data = state.files[file]?.data else { throw AuditStoreError.failed("\(file) is missing") }
            let start = min(Int(clamping: offset), data.count)
            let stop = max(start, min(end.map { Int(clamping: $0) } ?? data.count, data.count))
            let read = Data(data.dropFirst(start).prefix(stop - start))
            state.bytesRead[file, default: 0] += read.count
            return read
        }
    }

    public func lock() throws -> Bool {
        try state.withLock { state in
            if let failure = state.failure { throw AuditStoreError.failed(failure) }
            guard !state.heldElsewhere else { return false }
            state.locked = true
            return true
        }
    }

    public func unlock() {
        state.withLock { $0.locked = false }
    }

    public func begin(_ file: String, first line: Data) throws {
        try state.withLock { state in
            if let failure = state.failure { throw AuditStoreError.failed(failure) }
            guard state.files[file] == nil else { throw AuditStoreError.failed("\(file) exists") }
            if let current = state.current {
                state.files[current]?.flag = .immutable
            }
            state.files[file] = File(data: line, flag: .appendOnly)
            state.current = file
            state.offset = line.count
            state.moved = false
        }
    }

    // As FileAuditStore checks: a file open, at its path, of the size written, then the write.
    public func append(_ line: Data) throws {
        try state.withLock { state in
            guard let current = state.current else { throw AuditStoreError.failed("No file of the trail is open.") }
            // The size alone, so the append below changes the file's bytes in place rather than a copy of them.
            guard !state.moved, let size = state.files[current]?.data.count else { throw AuditStoreError.moved }
            guard size == state.offset else {
                throw AuditStoreError.changed(by: Int64(size - state.offset))
            }
            if let failure = state.failure { throw AuditStoreError.failed(failure) }
            state.files[current]?.data.append(line)
            state.offset += line.count
        }
    }

    public func whenDurable(_ body: @escaping @Sendable () -> Void) {
        body()
    }

    public func close() throws {
        state.withLock { state in
            if let current = state.current {
                state.files[current]?.flag = .immutable
            }
            state.current = nil
        }
    }

    public func seal(_ file: String) throws {
        state.withLock { $0.files[file]?.flag = .immutable }
    }

    public func remove(_ file: String) throws {
        try state.withLock { state in
            if let failure = state.removalFailure { throw AuditStoreError.failed(failure) }
            _ = state.files.removeValue(forKey: file)
        }
    }
}
