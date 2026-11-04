import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Logs in memory by file, with the times of their last writes, which a test may set.
public final class FakeEgressLog: EgressLog {
    private struct State {
        var files: [URL: [EgressRecord]] = [:]
        var written: [URL: Date] = [:]
        var purges: [(folder: URL, cutoff: Date, keeping: Set<VirtualMachineID>)] = []
    }

    private let state = Mutex(State())
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { .now }) {
        self.now = now
    }

    public func records(in file: URL) -> [EgressRecord] {
        state.withLock { $0.files[file.standardizedFileURL] ?? [] }
    }

    public var files: [URL] {
        state.withLock { Array($0.files.keys) }
    }

    public var purgeCount: Int {
        state.withLock { $0.purges.count }
    }

    public func setWritten(_ file: URL, at date: Date) {
        state.withLock { $0.written[file.standardizedFileURL] = date }
    }

    public func append(_ records: [EgressRecord], to file: URL) throws {
        let date = now()
        state.withLock {
            $0.files[file.standardizedFileURL, default: []] += records
            $0.written[file.standardizedFileURL] = date
        }
    }

    public func tail(of file: URL, limit: Int) throws -> [EgressRecord] {
        Array(records(in: file).suffix(limit))
    }

    public func purge(in folder: URL, writtenBefore cutoff: Date, keeping: Set<VirtualMachineID>) throws -> [URL] {
        state.withLock { state in
            state.purges.append((folder, cutoff, keeping))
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
