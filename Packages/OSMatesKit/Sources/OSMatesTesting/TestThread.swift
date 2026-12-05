import Foundation
import Synchronization

// Work that blocks, run on a thread of its own so it holds no thread of the cooperative pool the code under test needs.
public final class TestThread<Value: Sendable>: Sendable {
    private enum Ended: Sendable {
        case result(Result<Value, any Error>)
        case late, cancelled
    }

    private let state = Mutex<(result: Result<Value, any Error>?, waiters: [UUID: CheckedContinuation<Ended, Never>])>(
        (nil, [:]))

    public init(_ body: @escaping @Sendable () throws -> Value) {
        Thread { [self] in finish(Result { try body() }) }.start()
    }

    // Nil when `limit` passed first; a cancellation ends the wait, not the thread.
    public func value(within limit: Duration = .seconds(10)) async throws -> Value? {
        let id = UUID()
        let ended = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Ended, Never>) in
                let now = state.withLock { state -> Ended? in
                    if let result = state.result { return .result(result) }
                    if Task.isCancelled { return .cancelled }
                    state.waiters[id] = continuation
                    return nil
                }
                if let now {
                    continuation.resume(returning: now)
                } else {
                    let nanoseconds = Int(limit / .nanoseconds(1))
                    DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) { [weak self] in
                        self?.resume(id, .late)
                    }
                }
            }
        } onCancel: {
            resume(id, .cancelled)
        }
        switch ended {
        case .result(let result): return try result.get()
        case .late: return nil
        case .cancelled: throw CancellationError()
        }
    }

    private func resume(_ id: UUID, _ ended: Ended) {
        state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(returning: ended)
    }

    private func finish(_ result: Result<Value, any Error>) {
        let waiters = state.withLock { state in
            state.result = result
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters {
            waiter.resume(returning: .result(result))
        }
    }
}
