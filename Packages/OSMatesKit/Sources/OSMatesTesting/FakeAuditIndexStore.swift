import Foundation
import OSMatesApplication
import Synchronization

// The trail's saved machine summaries in memory, with how often each was saved.
public final class FakeAuditIndexStore: AuditIndexStore, Sendable {
    private struct State {
        var summaries: [String: AuditFileMachines] = [:]
        var saves: [String: Int] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public var saved: [String: AuditFileMachines] {
        state.withLock { $0.summaries }
    }

    public var saves: [String: Int] {
        state.withLock { $0.saves }
    }

    public func set(_ summary: AuditFileMachines?, of file: String) {
        state.withLock { $0.summaries[file] = summary }
    }

    public func summaries() throws -> [String: AuditFileMachines] {
        state.withLock { $0.summaries }
    }

    public func save(_ summary: AuditFileMachines, of file: String) throws {
        state.withLock { state in
            state.summaries[file] = summary
            state.saves[file, default: 0] += 1
        }
    }

    public func remove(_ file: String) throws {
        state.withLock { _ = $0.summaries.removeValue(forKey: file) }
    }
}
