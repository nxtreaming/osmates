import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Heads published, and the heads the system log gives back, or why it cannot.
public final class FakeAuditHeads: AuditHeads, Sendable {
    private let state = Mutex<(published: [AuditHead], logged: [AuditHead], failure: String?)>(([], [], nil))

    public init(logged: [AuditHead] = []) {
        state.withLock { $0.logged = logged }
    }

    public var published: [AuditHead] {
        state.withLock { $0.published }
    }

    public func log(_ heads: [AuditHead]) {
        state.withLock { $0.logged = heads }
    }

    public func fail(_ reason: String?) {
        state.withLock { $0.failure = reason }
    }

    public func publish(_ head: AuditHead) {
        state.withLock { $0.published.append(head) }
    }

    public func published(from start: Date, to end: Date) async throws -> [AuditHead] {
        try state.withLock { state in
            if let failure = state.failure { throw AuditHeadsFailure(reason: failure) }
            return state.logged
        }
    }
}

public struct AuditHeadsFailure: Error, CustomStringConvertible {
    public var reason: String
    public var description: String { reason }
}
