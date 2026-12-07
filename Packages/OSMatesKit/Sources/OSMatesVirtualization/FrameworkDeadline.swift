import Dispatch
import Foundation
import Synchronization

// A call to Virtualization.framework that answers through a completion handler, with a limit: the async forms of
// start and restore cannot be cancelled, and a task group that races one waits for it anyway (ADR-0078).
enum FrameworkDeadline {
    struct Passed: Error, Equatable {
        var after: Duration
    }

    // `body` runs at once, in the caller's isolation, and answers once; the limit passes on `clock` and ends on
    // `queue`, the machine's. An answer after the limit goes to `late`.
    nonisolated(nonsending) static func run<Value: Sendable>(
        within limit: Duration, on queue: DispatchQueue, clock: any Clock<Duration> = SuspendingClock(),
        late: @escaping @Sendable (Result<Value, any Error>) -> Void = { _ in },
        _ body: (_ answer: @escaping @Sendable (Result<Value, any Error>) -> Void) -> Void
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            let timer = Task {
                guard (try? await clock.sleep(for: limit)) != nil else { return }
                queue.async {
                    guard once.take() else { return }
                    continuation.resume(throwing: Passed(after: limit))
                }
            }
            body { result in
                if once.take() {
                    timer.cancel()
                    continuation.resume(with: result)
                } else {
                    late(result)
                }
            }
        }
    }
}

private final class Once: Sendable {
    private let taken = Mutex(false)

    func take() -> Bool {
        taken.withLock { taken in
            defer { taken = true }
            return !taken
        }
    }
}
