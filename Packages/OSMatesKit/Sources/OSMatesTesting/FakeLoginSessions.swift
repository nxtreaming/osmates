import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The person's login sessions as a test has them: the current one, and the login job's record, which may be missing
// or unreadable (ADR-0123 point 4).
public final class FakeLoginSessions: LoginSessions {
    private struct State {
        var current: LoginSession
        var recorded: LoginSession?
        var currentFailure: ServiceError?
        var recordFailure: ServiceError?
        var calls: [String] = []
    }

    private let state: Mutex<State>

    public init(current: LoginSession, recorded: LoginSession? = nil) {
        state = Mutex(State(current: current, recorded: recorded))
    }

    // "current", "recorded" and "record", in order.
    public var calls: [String] {
        state.withLock { $0.calls }
    }

    public var recordedSession: LoginSession? {
        state.withLock { $0.recorded }
    }

    // A new login, or a restart.
    public func begin(_ session: LoginSession) {
        state.withLock { $0.current = session }
    }

    public func failCurrent(with error: ServiceError) {
        state.withLock { $0.currentFailure = error }
    }

    public func failRecord(with error: ServiceError) {
        state.withLock { $0.recordFailure = error }
    }

    public func current() throws -> LoginSession {
        try state.withLock { state in
            state.calls.append("current")
            if let failure = state.currentFailure { throw failure }
            return state.current
        }
    }

    public func recorded() -> LoginSession? {
        state.withLock { state in
            state.calls.append("recorded")
            return state.recorded
        }
    }

    public func record(_ session: LoginSession) throws {
        try state.withLock { state in
            state.calls.append("record")
            if let failure = state.recordFailure { throw failure }
            state.recorded = session
        }
    }
}
