import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Logs in memory by file as lines, with the times of their last writes, which a test may set, and lines a rotation took
// away. A position's offset counts lines.
public final class FakeEgressLog: EgressLog {
    private struct State {
        var files: [URL: [Data]] = [:]
        var rotatedAway: [URL: Int] = [:]
        var written: [URL: Date] = [:]
        var reads = 0
    }

    static let identity = EgressLogPosition.File(device: 1, inode: 1)

    private let state = Mutex(State())
    private let readCount = CountWatch()
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { .now }) {
        self.now = now
    }

    public func records(in file: URL) -> [EgressRecord] {
        lines(in: file).compactMap { try? EgressRecord.decode(line: $0) }
    }

    public func lines(in file: URL) -> [Data] {
        state.withLock { $0.files[file.standardizedFileURL] ?? [] }
    }

    public var reads: Int {
        state.withLock { $0.reads }
    }

    // Returns once the log was read `count` times, as the reads come: false only when the test's time limit or its
    // cancel ended the wait.
    public func untilReads(_ count: Int) async -> Bool {
        await readCount.until { $0 == count }
    }

    // A line as another process may have left it.
    public func appendLine(_ line: Data, to file: URL) {
        state.withLock { $0.files[file.standardizedFileURL, default: []].append(line) }
    }

    // The oldest `count` lines leave, as the fourth rotation does.
    public func rotateAway(_ count: Int, of file: URL) {
        state.withLock { state in
            let key = file.standardizedFileURL
            let gone = min(count, state.files[key]?.count ?? 0)
            state.files[key]?.removeFirst(gone)
            state.rotatedAway[key, default: 0] += gone
        }
    }

    public var files: [URL] {
        state.withLock { Array($0.files.keys) }
    }

    public func setWritten(_ file: URL, at date: Date) {
        state.withLock { $0.written[file.standardizedFileURL] = date }
    }

    public func append(_ records: [EgressRecord], to file: URL) throws {
        let date = now()
        let lines = try records.map { Data(try $0.line().dropLast()) }
        state.withLock {
            $0.files[file.standardizedFileURL, default: []] += lines
            $0.written[file.standardizedFileURL] = date
        }
    }

    public func end(of file: URL) -> EgressLogPosition {
        state.withLock { state in
            let key = file.standardizedFileURL
            guard let lines = state.files[key] else { return .noFile }
            return EgressLogPosition(file: Self.identity, offset: UInt64((state.rotatedAway[key] ?? 0) + lines.count))
        }
    }

    public func read(_ file: URL, after position: EgressLogPosition, maxBytes: Int) throws -> EgressLogRead {
        state.withLock { state in
            state.reads += 1
            readCount.set(state.reads)
            let key = file.standardizedFileURL
            guard let lines = state.files[key] else { return EgressLogRead(lines: [], next: position) }
            let away = state.rotatedAway[key] ?? 0
            let from = position.file == nil ? 0 : Int(position.offset)
            let lost = from < away
            var taken: [Data] = []
            var room = maxBytes
            var next = max(from, away)
            while next - away < lines.count {
                let line = lines[next - away]
                guard line.count + 1 <= room else {
                    return EgressLogRead(
                        lines: taken, next: EgressLogPosition(file: Self.identity, offset: UInt64(next)), lost: lost,
                        more: true)
                }
                taken.append(line)
                room -= line.count + 1
                next += 1
            }
            return EgressLogRead(
                lines: taken, next: EgressLogPosition(file: Self.identity, offset: UInt64(next)), lost: lost)
        }
    }

    public func tail(of file: URL, limit: Int) throws -> [EgressRecord] {
        Array(records(in: file).suffix(limit))
    }

    public func purge(in folder: URL, writtenBefore cutoff: Date, keeping: Set<VirtualMachineID>) throws -> [URL] {
        state.withLock { state in
            let gone = state.written.filter { file, date in
                file.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL && date < cutoff
                    && !keeping.contains { file.lastPathComponent == "\($0).jsonl" }
            }.map(\.key)
            for file in gone {
                state.files[file] = nil
                state.written[file] = nil
            }
            return gone
        }
    }
}
