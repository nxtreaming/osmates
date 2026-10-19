import Foundation
import OSMatesApplication
import Synchronization
import Testing

// An operation that ignores cancellation does not hold its caller past the deadline.
@Suite(.timeLimit(.minutes(1))) struct DeadlineTests {
    @Test func anOperationThatNeverAnswersEndsAtTheDeadline() async throws {
        let cancelled = Mutex(false)
        let started = ContinuousClock.now

        await #expect(throws: DeadlineExceeded.self) {
            try await withDeadline(.milliseconds(200)) {
                await withTaskCancellationHandler {
                    // Answers only after a minute, whatever cancellation says.
                    try? await ContinuousClock().sleep(until: .now + .seconds(60))
                    return 1
                } onCancel: {
                    cancelled.withLock { $0 = true }
                }
            }
        }

        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(cancelled.withLock { $0 }, "the operation's task is cancelled")
    }

    @Test func aCancelledCallerIsAnsweredAtOnce() async throws {
        let caller = Task {
            try await withDeadline(.seconds(30)) {
                try await Task.sleep(for: .seconds(60))
                return 1
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now

        caller.cancel()

        await #expect(throws: CancellationError.self) { try await caller.value }
        #expect(ContinuousClock.now - started < .milliseconds(500))
    }

    @Test func anAnswerBeforeTheDeadlineIsReturned() async throws {
        #expect(try await withDeadline(.seconds(5)) { 42 } == 42)
    }

    @Test func anErrorIsPassedOn() async throws {
        struct Failed: Error {}

        await #expect(throws: Failed.self) {
            try await withDeadline(.seconds(5)) { () async throws -> Int in throw Failed() }
        }
    }
}
