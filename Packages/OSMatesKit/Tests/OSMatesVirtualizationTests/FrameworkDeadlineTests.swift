import Dispatch
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesVirtualization

// The framework's start and restore answer through a completion handler, which the limit races (ADR-0078).
@Suite(.timeLimit(.minutes(1))) struct FrameworkDeadlineTests {
    let queue = DispatchQueue(label: "com.osmates.tests.machine")

    final class Answers: Sendable {
        let late = Mutex<[Int]>([])
        let held = Mutex<(@Sendable (Result<Int, any Error>) -> Void)?>(nil)
    }

    @Test func aBodyThatNeverAnswersPassesTheLimit() async throws {
        let answers = Answers()
        let clock = ManualClock()
        let queue = queue
        let run = Task {
            let _: Int = try await FrameworkDeadline.run(within: .milliseconds(50), on: queue, clock: clock) {
                answer in answers.held.withLock { $0 = answer }
            }
        }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(49))
        #expect(clock.sleepers == 1, "not before the limit")

        clock.advance(by: .milliseconds(1))
        await #expect(throws: FrameworkDeadline.Passed(after: .milliseconds(50))) { try await run.value }
    }

    @Test func aBodyThatAnswersInTimeGivesItsValue() async throws {
        let value = try await FrameworkDeadline.run(within: .seconds(1), on: queue) { answer in
            queue.asyncAfter(deadline: .now() + .milliseconds(10)) { answer(.success(3)) }
        }
        #expect(value == 3)
    }

    @Test func aLateAnswerGoesToTheLateHandlerAndResumesNothing() async throws {
        let answers = Answers()
        await #expect(throws: FrameworkDeadline.Passed.self) {
            try await FrameworkDeadline.run(
                within: .milliseconds(20), on: queue,
                late: { (result: Result<Int, any Error>) in
                    if case .success(let value) = result { answers.late.withLock { $0.append(value) } }
                },
                { answer in answers.held.withLock { $0 = answer } })
        }
        answers.held.withLock { $0 }?(.success(9))
        #expect(answers.late.withLock { $0 } == [9])
    }

    // The timer and the answer on the machine's queue at once: one resumes, the other goes to `late`.
    @Test func resumesOnceWhenTheAnswerAndTheTimerMeet() async throws {
        for _ in 0..<20 {
            let answers = Answers()
            let result = await Result {
                try await FrameworkDeadline.run(
                    within: .milliseconds(5), on: queue,
                    late: { (result: Result<Int, any Error>) in
                        if case .success(let value) = result { answers.late.withLock { $0.append(value) } }
                    },
                    { answer in queue.asyncAfter(deadline: .now() + .milliseconds(5)) { answer(.success(1)) } })
            }
            try await Task.sleep(for: .milliseconds(20))
            switch result {
            case .success: #expect(answers.late.withLock { $0 }.isEmpty)
            case .failure: #expect(answers.late.withLock { $0 } == [1])
            }
        }
    }
}
