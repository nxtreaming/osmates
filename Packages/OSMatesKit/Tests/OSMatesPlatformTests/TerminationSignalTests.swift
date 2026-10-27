import Darwin
import OSMatesPlatform
import Synchronization
import Testing

// The worker's SIGTERM handler, on signals whose default action is to do nothing, so that a test cannot end the
// process (ADR-0060).
@Suite(.timeLimit(.minutes(1))) struct TerminationSignalTests {
    final class Exits: Sendable {
        private let codes = Mutex<[Int32]>([])

        func record(_ code: Int32) {
            codes.withLock { $0.append(code) }
        }

        var all: [Int32] {
            codes.withLock { $0 }
        }
    }

    // The bound's timer, which the test fires itself.
    final class Timers: Sendable {
        private let started = Mutex<[(delay: Duration, fire: @Sendable () -> Void)]>([])

        func start(_ delay: Duration, _ fire: @escaping @Sendable () -> Void) {
            started.withLock { $0.append((delay, fire)) }
        }

        var delays: [Duration] {
            started.withLock { $0.map(\.delay) }
        }

        func fire() {
            for timer in started.withLock({ $0 }) {
                timer.fire()
            }
        }
    }

    // A gate the terminate waits at until the test opens it.
    final class Gate: Sendable {
        private let state = Mutex<(isOpen: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

        func wait() async {
            await withCheckedContinuation { continuation in
                let isOpen = state.withLock { state in
                    if !state.isOpen {
                        state.waiting.append(continuation)
                    }
                    return state.isOpen
                }
                if isOpen {
                    continuation.resume()
                }
            }
        }

        func open() {
            let waiting = state.withLock { state in
                state.isOpen = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for continuation in waiting {
                continuation.resume()
            }
        }
    }

    // Bounded by the suite's time limit, not by a wait of its own.
    func until(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func exitsOnceTheMachineHasStopped() async throws {
        let (exits, terminations, timers) = (Exits(), Exits(), Timers())
        let handler = TerminationSignal(
            SIGWINCH, bound: .seconds(30), terminate: { terminations.record(0) }, exit: { exits.record($0) },
            after: timers.start)

        kill(getpid(), SIGWINCH)
        kill(getpid(), SIGWINCH)
        try await until { !exits.all.isEmpty }
        timers.fire()

        #expect(terminations.all.count == 1)
        #expect(timers.delays == [.seconds(30)])
        #expect(exits.all == [EXIT_SUCCESS], "the bound after the exit does nothing")
        withExtendedLifetime(handler) {}
    }

    @Test func exitsAtTheBoundWhenTheMachineDoesNotStop() async throws {
        let (exits, timers, gate) = (Exits(), Timers(), Gate())
        let handler = TerminationSignal(
            SIGINFO, bound: .milliseconds(300), terminate: { await gate.wait() }, exit: { exits.record($0) },
            after: timers.start)

        kill(getpid(), SIGINFO)
        try await until { !timers.delays.isEmpty }
        #expect(exits.all.isEmpty, "the machine still stops")
        timers.fire()
        try await until { !exits.all.isEmpty }
        gate.open()

        #expect(timers.delays == [.milliseconds(300)])
        #expect(exits.all == [EXIT_FAILURE])
        withExtendedLifetime(handler) {}
    }

    // The worker's own timer: a bound cut to whole seconds would end it at once, before its disks are written. Checked
    // from below only, as load delays a timer and never hastens it; one that never fires meets the time limit.
    @Test func theTimerWaitsForTheWholeBound() async {
        let started = ContinuousClock.now

        let fired = await withCheckedContinuation { continuation in
            TerminationSignal.after(.milliseconds(50)) { continuation.resume(returning: ContinuousClock.now) }
        }

        #expect(fired - started >= .milliseconds(50))
    }
}
