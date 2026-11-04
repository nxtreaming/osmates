import Foundation
import IOKit.pwr_mgt
import OSMatesRemote
import Synchronization
import Testing

// ADR-0150 point 10; MCPEndpointTests has which requests count.
@Suite(.timeLimit(.minutes(1))) struct NetworkActivityTests {
    final class Declarations: Sendable {
        let passed = Mutex<[IOPMAssertionID]>([])

        func declare(_ previous: IOPMAssertionID) -> IOPMAssertionID {
            passed.withLock { $0.append(previous) }
            return 77
        }
    }

    @Test func atMostOnceEvery10SecondsWithTheSameAssertion() {
        let declarations = Declarations()
        let activity = NetworkClientActivity(declare: declarations.declare)
        let start = ContinuousClock.now
        activity.clientActed(at: start)
        activity.clientActed(at: start + .seconds(9))
        activity.clientActed(at: start + .seconds(10))
        activity.clientActed(at: start + .seconds(12))
        #expect(declarations.passed.withLock { $0 } == [0, 77])
    }
}
