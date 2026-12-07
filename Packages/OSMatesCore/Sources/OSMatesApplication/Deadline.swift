import Foundation
import Synchronization

public struct DeadlineExceeded: Error, CustomStringConvertible {
    public var duration: Duration

    public init(_ duration: Duration) {
        self.duration = duration
    }

    public var description: String { "The operation did not finish within \(duration)." }
}

// Answers on the first of the operation's result, the deadline and the caller's cancellation. A task group would wait
// for an operation that ignores cancellation, so the operation runs in a task of its own, cancelled and left behind.
public func withDeadline<T: Sendable>(
    _ duration: Duration, operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withDeadline(duration, standingStill: { .zero }, operation: operation)
}

// The deadline stands still while `held`, a total that only grows, does: as while a paused machine's guest is held
// (ADR-0071). It counts the suspending clock, so a sleep of the Mac, when nothing runs, does not count (ADR-0109).
public func withDeadline<T: Sendable>(
    _ duration: Duration, standingStill held: @escaping @Sendable () async -> Duration,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withDeadline(duration, on: SuspendingClock(), standingStill: held, operation: operation)
}

public func withDeadline<T: Sendable>(
    _ duration: Duration, on clock: some Clock<Duration>,
    standingStill held: @escaping @Sendable () async -> Duration = { .zero },
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let gate = DeadlineGate<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            gate.start(continuation)
            gate.keep(
                Task {
                    do {
                        gate.finish(.success(try await operation()))
                    } catch {
                        gate.finish(.failure(error))
                    }
                })
            gate.keep(
                Task {
                    let start = clock.now
                    let heldBefore = await held()
                    var remaining = duration
                    repeat {
                        guard (try? await clock.sleep(for: remaining)) != nil else { return }
                        let heldSince = await held() - heldBefore
                        remaining = duration - (start.duration(to: clock.now) - heldSince)
                    } while remaining > .zero
                    gate.finish(.failure(DeadlineExceeded(duration)))
                })
        }
    } onCancel: {
        gate.finish(.failure(CancellationError()))
    }
}

private final class DeadlineGate<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, any Error>?
        var result: Result<T, any Error>?
        var tasks: [Task<Void, Never>] = []
    }

    private let state = Mutex(State())

    func start(_ continuation: CheckedContinuation<T, any Error>) {
        let finished = state.withLock { state in
            if state.result == nil { state.continuation = continuation }
            return state.result
        }
        if let finished { continuation.resume(with: finished) }
    }

    func keep(_ task: Task<Void, Never>) {
        let isFinished = state.withLock { state in
            if state.result == nil { state.tasks.append(task) }
            return state.result != nil
        }
        if isFinished { task.cancel() }
    }

    func finish(_ outcome: Result<T, any Error>) {
        let (waiting, running) = state.withLock { state -> (CheckedContinuation<T, any Error>?, [Task<Void, Never>]) in
            guard state.result == nil else { return (nil, []) }
            state.result = outcome
            defer {
                state.continuation = nil
                state.tasks = []
            }
            return (state.continuation, state.tasks)
        }
        waiting?.resume(with: outcome)
        for task in running {
            task.cancel()
        }
    }
}

// Now on `clock`, as an instant of the suspending clock, for code that keeps suspending instants and counts on a clock
// a test moves.
func suspendingInstants<C: Clock<Duration>>(on clock: C) -> @Sendable () -> SuspendingClock.Instant {
    if let clock = clock as? SuspendingClock { return { clock.now } }
    let (origin, start) = (SuspendingClock.now, clock.now)
    return { origin.advanced(by: start.duration(to: clock.now)) }
}
