import Foundation
import Synchronization
import Testing

@testable import OSMatesEgress

// The filter reads its port's readable handler for each frame it sends on its own. A Debug build that kept wrapping the
// stored handler at each read overflowed the stack of the thread that cleared it at the link's stop.
@Suite(.timeLimit(.minutes(1)))
struct PortHandlerTests {
    @Test func readsTheHandlerManyTimesThenLetsItGo() async {
        let rig = FilterRig(policy: .open)
        let port = Port(filter: rig.filter, upstream: FakeLink().link)
        let calls = Atomic(0)
        port.onReadable { calls.add(1, ordering: .relaxed) }
        let reads = 200_000
        for _ in 0..<reads {
            port.notifyReadable()
        }
        await withCheckedContinuation { done in
            rig.filter.queue.async { done.resume() }
        }

        port.onReadable(nil)
        port.notifyReadable()
        await withCheckedContinuation { done in
            rig.filter.queue.async { done.resume() }
        }

        #expect(calls.load(ordering: .relaxed) == reads)
        port.stop()
    }
}
