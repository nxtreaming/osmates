import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// Nothing but a release reaches the machine after a view's input is 10 seconds old or its view ended (ADR-0174).
@Suite(.timeLimit(.minutes(1))) struct ViewInputGateTests {
    final class Clock: Sendable {
        let base = ContinuousClock.Instant.now
        private let elapsed = Mutex(Duration.zero)

        var now: ContinuousClock.Instant { base + elapsed.withLock { $0 } }

        func advance(_ by: Duration) {
            elapsed.withLock { $0 += by }
        }
    }

    @Test func aHandOffRunsOnlyWhileTheViewIsOpenAndBeforeItsDeadline() throws {
        let clock = Clock()
        let gate = ViewInputGate(opened: clock.base, now: { clock.now })
        clock.advance(.milliseconds(1_250))
        #expect(gate.mark == 1_250)
        let deadline = gate.deadline(after: 1_000)
        var handed = 0
        #expect(try deadline.admit { handed += 1 } == .delivered)
        clock.advance(.milliseconds(9_750))
        #expect(try deadline.admit { handed += 1 } == .delivered, "exactly 10 seconds after the mark")
        clock.advance(.milliseconds(1))
        #expect(!deadline.isLive)
        #expect(try deadline.admit { handed += 1 } == .expired)
        let fresh = gate.deadline(after: gate.mark)
        gate.close()
        #expect(try fresh.admit { handed += 1 } == .closed)
        #expect(handed == 2)
    }

    // The view's end waits for a hand-off already inside the gate, and none submits after it returns.
    @Test func closeWaitsForAHandOffUnderWayAndAdmitsNoneAfter() async throws {
        let gate = ViewInputGate()
        let deadline = gate.deadline(after: gate.mark)
        let entered = FakeSignal()
        let submitted = Mutex(0)
        // The hand-off and the close each block their thread, so each runs on one of its own.
        let handing = TestThread {
            try deadline.admit {
                entered.changed()
                Thread.sleep(forTimeInterval: 0.2)
                submitted.withLock { $0 += 1 }
            }
        }
        #expect(await entered.wait(after: 0, upTo: .seconds(10)), "the hand-off is under way")
        let closing = TestThread {
            gate.close()
            return submitted.withLock { $0 }
        }
        #expect(try await closing.value() == 1, "close returned only once the hand-off submitted")
        #expect(try await handing.value() == .delivered)
        #expect(try deadline.admit { submitted.withLock { $0 += 1 } } == .closed)
        #expect(submitted.withLock { $0 } == 1)
    }
}
