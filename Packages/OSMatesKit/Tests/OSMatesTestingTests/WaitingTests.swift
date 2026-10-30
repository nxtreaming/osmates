import Foundation
import OSMatesTesting
import Testing

// A wait counts the clock it is given, as the soak's waits count the suspending clock (ADR-0118).
@Suite(.timeLimit(.minutes(1))) struct WaitingTests {
    // Moves the clock once the waiter sleeps on it.
    static func step(_ clock: ManualClock, by duration: Duration = .seconds(1)) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while clock.sleepers == 0 {
            try #require(ContinuousClock.now < deadline, "the wait never slept on the clock")
            try await Task.sleep(for: .milliseconds(1))
        }
        clock.advance(by: duration)
    }

    @Test func countsTheGivenClock() async throws {
        let clock = ManualClock()
        let checks = Locked(0)
        let wait = Task {
            try await Waiting.until(on: clock, timeout: .seconds(30), every: .seconds(1)) {
                checks.withLock { $0 += 1 }
                return false
            }
        }
        for _ in 1...30 {
            try await Self.step(clock)
        }

        #expect(try await wait.value == false)
        #expect(checks.value == 31)
    }

    @Test func ignoresTimeTheClockDoesNotCount() async throws {
        let clock = ManualClock()
        let ended = Locked(false)
        let wait = Task {
            defer { ended.withLock { $0 = true } }
            return try await Waiting.until(on: clock, timeout: .seconds(1), every: .seconds(1)) { false }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!ended.value, "the wait ended while its clock stood still")
        try await Self.step(clock)

        #expect(try await wait.value == false)
    }

    @Test func returnsAtTheFirstTrue() async throws {
        let clock = ManualClock()
        let checks = Locked(0)
        let wait = Task {
            try await Waiting.until(on: clock, timeout: .seconds(30), every: .seconds(1)) {
                checks.withLock {
                    $0 += 1
                    return $0
                } == 3
            }
        }
        for _ in 1...2 {
            try await Self.step(clock)
        }

        #expect(try await wait.value)
        #expect(checks.value == 3)
        #expect(clock.now.offset == .seconds(2))
    }
}
