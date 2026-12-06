import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakePermissionStore: PermissionStore {
    private let state = Mutex<(book: PermissionBook?, saves: Int, failure: String?)>((nil, 0, nil))
    private let gate = BlockingGate()
    private let waiting = Mutex(0)
    private let arrivals = FakeSignal()

    public init(_ book: PermissionBook? = nil) {
        state.withLock { $0.book = book }
    }

    public var book: PermissionBook? {
        state.withLock { $0.book }
    }

    public var saves: Int {
        state.withLock { $0.saves }
    }

    public func load() throws -> PermissionBook {
        state.withLock { $0.book } ?? PermissionBook()
    }

    // Every save fails with this reason, as on a full volume; nil saves again.
    public func fail(_ reason: String?) {
        state.withLock { $0.failure = reason }
    }

    // Saves block from now until `releaseSaves`, as on a slow volume, with AgentAccess busy in them meanwhile.
    public func holdSaves() {
        gate.hold()
    }

    public func releaseSaves() {
        waiting.withLock { $0 = 0 }
        gate.release()
    }

    // Saves block while `body` runs, and are released however it ends.
    public func withSavesHeld<Value>(_ body: () async throws -> Value) async rethrows -> Value {
        holdSaves()
        defer { releaseSaves() }
        return try await body()
    }

    public var savesWaiting: Int { waiting.withLock { $0 } }

    // Returns once a save waits at the gate; throws once `limit` passed first, or on a cancellation.
    public func untilASaveWaits(within limit: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + limit
        while true {
            let seen = arrivals.version
            if savesWaiting > 0 { return }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw WaitedPastLimit(what: "A held save", limit: limit) }
            await arrivals.wait(after: seen, upTo: deadline - .now)
        }
    }

    public func save(_ book: PermissionBook) throws {
        let holds = waiting.withLock { waiting in
            guard gate.isHeld else { return false }
            waiting += 1
            return true
        }
        if holds {
            arrivals.changed()
            guard gate.pass() else { throw HeldPastLimit(call: "A permission save") }
        }
        try state.withLock { state in
            if let failure = state.failure { throw CocoaError(.fileWriteOutOfSpace, userInfo: ["reason": failure]) }
            state.book = book.stored
            state.saves += 1
        }
    }
}
