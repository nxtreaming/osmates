import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakePermissionStore: PermissionStore {
    private let state = Mutex<(book: PermissionBook?, saves: Int, failure: String?)>((nil, 0, nil))
    private let held = Mutex<(gate: DispatchSemaphore?, waiting: Int, watchers: [CheckedContinuation<Void, Never>])>(
        (nil, 0, []))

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
        held.withLock { $0.gate = DispatchSemaphore(value: 0) }
    }

    public func releaseSaves() {
        let (gate, waiting) = held.withLock { held in
            defer { (held.gate, held.waiting) = (nil, 0) }
            return (held.gate, held.waiting)
        }
        for _ in 0..<waiting {
            gate?.signal()
        }
    }

    public var savesWaiting: Int { held.withLock { $0.waiting } }

    // Returns once a save waits at the gate, so a test acts while AgentAccess is busy in it.
    public func untilASaveWaits() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiting = held.withLock { held in
                if held.waiting == 0 {
                    held.watchers.append(continuation)
                }
                return held.waiting > 0
            }
            if waiting {
                continuation.resume()
            }
        }
    }

    public func save(_ book: PermissionBook) throws {
        let (gate, watchers) = held.withLock { held -> (DispatchSemaphore?, [CheckedContinuation<Void, Never>]) in
            guard held.gate != nil else { return (nil, []) }
            held.waiting += 1
            defer { held.watchers = [] }
            return (held.gate, held.watchers)
        }
        for watcher in watchers {
            watcher.resume()
        }
        gate?.wait()
        try state.withLock { state in
            if let failure = state.failure { throw CocoaError(.fileWriteOutOfSpace, userInfo: ["reason": failure]) }
            state.book = book.stored
            state.saves += 1
        }
    }
}
