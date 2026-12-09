import Foundation
import Synchronization

// A count a fake keeps, which a test waits on without a timer: each change looks at the waits, so a busy runner only
// delays them, and the test's time limit or its cancel ends one.
public final class CountWatch: Sendable {
    private struct State {
        var count = 0
        var waits: [UUID: (holds: @Sendable (Int) -> Bool, continuation: CheckedContinuation<Void, Never>)] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public var count: Int {
        state.withLock { $0.count }
    }

    public func set(_ count: Int) {
        change { $0 = count }
    }

    public func add(_ amount: Int = 1) {
        change { $0 += amount }
    }

    private func change(_ body: (inout Int) -> Void) {
        let due = state.withLock { state in
            body(&state.count)
            let count = state.count
            let due = state.waits.filter { $0.value.holds(count) }
            for id in due.keys {
                state.waits[id] = nil
            }
            return due.values.map(\.continuation)
        }
        for continuation in due {
            continuation.resume()
        }
    }

    // Whether the count held once the wait ended: false only for a cancelled wait.
    public func until(_ holds: @escaping @Sendable (Int) -> Bool) async -> Bool {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now = state.withLock { state in
                    guard !holds(state.count), !Task.isCancelled else { return true }
                    state.waits[id] = (holds, continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waits.removeValue(forKey: id) }?.continuation.resume()
        }
        return holds(count)
    }
}
