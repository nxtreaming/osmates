import Foundation
import OSMatesApplication
import Synchronization
import Testing

// An operation that ignores cancellation does not hold its caller past the deadline.
@Suite(.timeLimit(.minutes(1))) struct DeadlineTests {
    // The operation answers only after the caller has its answer, so that answer is the deadline's.
    @Test func anOperationThatNeverAnswersEndsAtTheDeadline() async throws {
        let answer = Answer()
        defer { answer.give() }
        let cancelled = Mutex(false)
        let started = ContinuousClock.now

        await #expect(throws: DeadlineExceeded.self) {
            try await withDeadline(.milliseconds(200)) {
                await withTaskCancellationHandler {
                    await answer.wait()
                    return 1
                } onCancel: {
                    cancelled.withLock { $0 = true }
                }
            }
        }

        #expect(ContinuousClock.now - started >= .milliseconds(200), "not before the deadline")
        // The operation's task is cancelled just after the caller has its answer.
        let bound = ContinuousClock.now + .seconds(10)
        while !cancelled.withLock({ $0 }), ContinuousClock.now < bound {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(cancelled.withLock { $0 }, "the operation's task is cancelled")
    }

    // Neither the operation, which ignores cancellation and answers only when the test lets it, nor the deadline, an
    // hour away, can answer the caller: only its cancellation can.
    @Test func aCancelledCallerIsAnsweredAtOnce() async throws {
        let (started, starting) = AsyncStream.makeStream(of: Void.self)
        let answer = Answer()
        let caller = Task {
            try await withDeadline(.seconds(3600)) {
                starting.yield()
                await answer.wait()
                return 1
            }
        }
        for await _ in started { break }

        caller.cancel()

        await #expect(throws: CancellationError.self) { try await caller.value }
        answer.give()
    }

    // Resumes its waiters only when given, whatever cancellation says.
    final class Answer: Sendable {
        private let state = Mutex((given: false, waiters: [CheckedContinuation<Void, Never>]()))

        func wait() async {
            await withCheckedContinuation { continuation in
                let given = state.withLock { state in
                    if !state.given { state.waiters.append(continuation) }
                    return state.given
                }
                if given { continuation.resume() }
            }
        }

        func give() {
            let waiters = state.withLock { state in
                state.given = true
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters { waiter.resume() }
        }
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
