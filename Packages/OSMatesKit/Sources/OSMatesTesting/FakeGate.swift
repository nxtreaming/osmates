import Foundation
import Synchronization

// While it is held, each pass waits for the release on a continuation, so a held fake keeps no thread.
public final class FakeGate: Sendable {
    private struct State {
        var held = false
        var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public var isHeld: Bool {
        get { state.withLock { $0.held } }
        set {
            if newValue {
                hold()
            } else {
                release()
            }
        }
    }

    public var waiting: Int {
        state.withLock { $0.waiters.count }
    }

    public func hold() {
        state.withLock { $0.held = true }
    }

    public func release() {
        let waiters = state.withLock { state in
            state.held = false
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    // Returns at once while the gate is open; a cancellation ends the wait with CancellationError.
    public func pass() async throws {
        enum Now {
            case pass, cancelled, wait
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let now = state.withLock { state -> Now in
                    guard state.held else { return .pass }
                    guard !Task.isCancelled else { return .cancelled }
                    state.waiters[id] = continuation
                    return .wait
                }
                switch now {
                case .pass: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .wait: break
                }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }
}

// What a test's wait on a fake throws when its limit passed before what it waited for came.
public struct WaitedPastLimit: Error, CustomStringConvertible {
    public let what: String
    public let limit: Duration

    public init(what: String, limit: Duration) {
        self.what = what
        self.limit = limit
    }

    public var description: String {
        "\(what) did not come within \(limit)."
    }
}

// Wakes those that wait for a change, without polling.
public final class FakeSignal: Sendable {
    private let state = Mutex<(version: UInt64, waiters: [UUID: CheckedContinuation<Void, Never>])>((0, [:]))

    public init() {}

    public var version: UInt64 {
        state.withLock { $0.version }
    }

    public func changed() {
        let waiters = state.withLock { state in
            state.version &+= 1
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    // Once the version is past `seen`, or the task is cancelled.
    public func wait(after seen: UInt64) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now = state.withLock { state in
                    guard state.version == seen, !Task.isCancelled else { return true }
                    state.waiters[id] = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
        }
    }

    // Once the version is past `seen`, or `limit` passes; true when the version moved.
    @discardableResult
    public func wait(after seen: UInt64, upTo limit: Duration) async -> Bool {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.wait(after: seen) }
            group.addTask {
                do { try await Task.sleep(for: limit) } catch {}
            }
            await group.next()
            group.cancelAll()
        }
        return version != seen
    }
}
