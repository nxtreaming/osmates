import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesApplication

// ADR-0104: the line of macOS starts and installations, first in, first out.
@Suite struct StartLineTests {
    let a = StartLine.Entry(id: VirtualMachineID(), name: "mac3", kind: .start(StartOptions(queue: true)))
    let b = StartLine.Entry(id: VirtualMachineID(), name: "mac4", kind: .installation)
    let c = StartLine.Entry(id: VirtualMachineID(), name: "mac5", kind: .start(StartOptions(queue: true)))

    @Test func keepsTheOrderTheyCameIn() {
        var queue = StartLine()
        #expect(queue.enqueue(a) == 1 && queue.enqueue(b) == 2 && queue.enqueue(c) == 3)
        #expect(queue.enqueue(a) == 1, "one already in line keeps its place")
        #expect(queue.head == a)
        #expect(queue.entries.map(\.name) == ["mac3", "mac4", "mac5"])
    }

    @Test func placesFollowARemoval() {
        var queue = StartLine()
        for entry in [a, b, c] { queue.enqueue(entry) }
        #expect(queue.remove(b.id) == b)
        #expect(queue.remove(b.id) == nil)
        #expect(queue.place(of: c.id) == 2)
        #expect(queue.wait(for: c.id, running: ["mac1", "mac2"])?.place == 2)
        #expect(queue.wait(for: b.id, running: []) == nil)
    }

    @Test func aHeadTheFrameworkRefusedGoesBackFirst() {
        var queue = StartLine()
        for entry in [a, b] { queue.enqueue(entry) }
        let head = queue.remove(a.id)!
        queue.putBackFirst(head)
        #expect(queue.entries.map(\.name) == ["mac3", "mac4"])
    }

    @Test func drainingReturnsEveryEntryAndLeavesItEmpty() {
        var queue = StartLine()
        for entry in [a, b, c] { queue.enqueue(entry) }
        #expect(queue.drain() == [a, b, c])
        #expect(queue.isEmpty && queue.head == nil)
    }

    @Test func theHeadGoesOnlyWhileAPlaceIsFree() {
        var queue = StartLine()
        for entry in [a, b, c] { queue.enqueue(entry) }
        #expect(queue.next(room: 1) == a)
        #expect(queue.next(room: 0) == nil)
        #expect(queue.waiting(besides: a.id).map(\.name) == ["mac4", "mac5"])
        #expect(
            queue.wait(for: b.id, running: ["mac1", "mac2"])?.description
                == "Waiting for mac1 or mac2 to stop: Apple Virtualization runs at most two macOS machines at once, "
                + "second in line")
    }
}
