import Observation
import Synchronization
import Testing

// Looks again at each change of the observable state the condition read, never on a timer, so a busy main actor only
// delays it. The test's time limit or its cancel ends the wait, which then fails.
@MainActor
public func observing(
    _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool
) async throws {
    while !condition(), !Task.isCancelled {
        let change = Change()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                change.wait(continuation)
                withObservationTracking {
                    _ = condition()
                } onChange: {
                    change.happen()
                }
            }
        } onCancel: {
            change.happen()
        }
    }
    try #require(
        condition(), comment ?? Comment(rawValue: "The condition did not hold before the test was cancelled."),
        sourceLocation: sourceLocation)
}

private final class Change: Sendable {
    private let state = Mutex<(waiter: CheckedContinuation<Void, Never>?, happened: Bool)>((nil, false))

    func wait(_ continuation: CheckedContinuation<Void, Never>) {
        let now = state.withLock { state in
            guard !state.happened else { return true }
            state.waiter = continuation
            return false
        }
        if now { continuation.resume() }
    }

    func happen() {
        let waiter = state.withLock { state in
            state.happened = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }
}
