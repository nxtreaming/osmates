import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// One fetch of a cache entry that every creation of the image waits on, each with its own progress. A cancelled
// caller stops waiting at once; the fetch is cancelled when no caller is left, and keeps its partial file then.
final class SharedFetch: Sendable {
    private struct Caller {
        var progress: ImageProgress
        var continuation: CheckedContinuation<Void, any Error>?
    }

    private struct State {
        var callers: [UUID: Caller] = [:]
        var last: CreationStep?
        var outcome: Result<Void, any Error>?
        var isAbandoned = false
        var task: Task<Void, Never>?
    }

    private let state = Mutex(State())

    // Nil once every caller has left: the fetch is ending, and a new caller needs a fetch of its own.
    func join(_ progress: @escaping ImageProgress) -> UUID? {
        let id = UUID()
        let (joined, last) = state.withLock { state -> (Bool, CreationStep?) in
            guard !state.isAbandoned else { return (false, nil) }
            state.callers[id] = Caller(progress: progress)
            return (true, state.last)
        }
        guard joined else { return nil }
        if let last {
            progress(last)
        }
        return id
    }

    func start(_ work: @escaping @Sendable (@escaping ImageProgress) async throws -> Void) {
        let task = Task {
            let outcome: Result<Void, any Error>
            do {
                try await work { step in self.report(step) }
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            self.finish(outcome)
        }
        state.withLock { $0.task = task }
    }

    func wait(_ id: UUID) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Result<Void, any Error>? = state.withLock { state in
                    guard state.callers[id] != nil else { return .failure(CancellationError()) }
                    if let outcome = state.outcome {
                        state.callers[id] = nil
                        return outcome
                    }
                    state.callers[id]?.continuation = continuation
                    return nil
                }
                if let outcome {
                    continuation.resume(with: outcome)
                }
            }
        } onCancel: {
            leave(id)
        }
    }

    // Every caller left it, and it is ending.
    var isAbandoned: Bool {
        state.withLock { $0.isAbandoned }
    }

    func ended() async {
        await state.withLock { $0.task }?.value
    }

    private func leave(_ id: UUID) {
        let (caller, task) = state.withLock { state -> (Caller?, Task<Void, Never>?) in
            let caller = state.callers.removeValue(forKey: id)
            guard caller != nil, state.callers.isEmpty, state.outcome == nil else { return (caller, nil) }
            state.isAbandoned = true
            return (caller, state.task)
        }
        caller?.continuation?.resume(throwing: CancellationError())
        task?.cancel()
    }

    private func report(_ step: CreationStep) {
        let callers = state.withLock { state in
            state.last = step
            return Array(state.callers.values)
        }
        for caller in callers {
            caller.progress(step)
        }
    }

    private func finish(_ outcome: Result<Void, any Error>) {
        let waiting = state.withLock { state in
            state.outcome = outcome
            let waiting = state.callers.values.compactMap(\.continuation)
            state.callers = state.callers.filter { $0.value.continuation == nil }
            return waiting
        }
        for continuation in waiting {
            continuation.resume(with: outcome)
        }
    }
}
