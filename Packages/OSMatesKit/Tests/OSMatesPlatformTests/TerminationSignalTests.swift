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

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func exitsOnceTheMachineHasStopped() async throws {
        let (exits, terminations) = (Exits(), Exits())
        let handler = TerminationSignal(
            SIGWINCH, bound: .seconds(30), terminate: { terminations.record(0) }, exit: { exits.record($0) })

        kill(getpid(), SIGWINCH)
        kill(getpid(), SIGWINCH)
        try await eventually { !exits.all.isEmpty }
        try await Task.sleep(for: .milliseconds(200))

        #expect(terminations.all.count == 1)
        #expect(exits.all == [EXIT_SUCCESS])
        withExtendedLifetime(handler) {}
    }

    @Test func exitsAtTheBoundWhenTheMachineDoesNotStop() async throws {
        let exits = Exits()
        let handler = TerminationSignal(
            SIGINFO, bound: .milliseconds(300), terminate: { try? await Task.sleep(for: .seconds(20)) },
            exit: { exits.record($0) })

        let signalled = ContinuousClock.now
        kill(getpid(), SIGINFO)
        try await eventually { !exits.all.isEmpty }

        #expect(exits.all == [EXIT_FAILURE])
        #expect(ContinuousClock.now - signalled < .seconds(3))
        withExtendedLifetime(handler) {}
    }
}
