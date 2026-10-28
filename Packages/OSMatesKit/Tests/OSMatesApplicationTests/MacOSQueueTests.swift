import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesApplication

// ADR-0104: the line of macOS starts and installations, first in, first out.
@Suite struct MacOSQueueTests {
    let a = MacOSQueue.Entry(id: VirtualMachineID(), name: "mac3", kind: .start(StartOptions(queue: true)))
    let b = MacOSQueue.Entry(id: VirtualMachineID(), name: "mac4", kind: .installation)
    let c = MacOSQueue.Entry(id: VirtualMachineID(), name: "mac5", kind: .start(StartOptions(queue: true)))

    @Test func keepsTheOrderTheyCameIn() {
        var queue = MacOSQueue()
        #expect(queue.enqueue(a) == 1 && queue.enqueue(b) == 2 && queue.enqueue(c) == 3)
        #expect(queue.enqueue(a) == 1, "one already in line keeps its place")
        #expect(queue.head == a)
        #expect(queue.entries.map(\.name) == ["mac3", "mac4", "mac5"])
    }

    @Test func placesFollowARemoval() {
        var queue = MacOSQueue()
        for entry in [a, b, c] { queue.enqueue(entry) }
        #expect(queue.remove(b.id) == b)
        #expect(queue.remove(b.id) == nil)
        #expect(queue.place(of: c.id) == 2)
        #expect(queue.wait(for: c.id, running: ["mac1", "mac2"])?.place == 2)
        #expect(queue.wait(for: b.id, running: []) == nil)
    }

    @Test func aHeadTheFrameworkRefusedGoesBackFirst() {
        var queue = MacOSQueue()
        for entry in [a, b] { queue.enqueue(entry) }
        let head = queue.remove(a.id)!
        queue.putBackFirst(head)
        #expect(queue.entries.map(\.name) == ["mac3", "mac4"])
    }

    @Test func drainingReturnsEveryEntryAndLeavesItEmpty() {
        var queue = MacOSQueue()
        for entry in [a, b, c] { queue.enqueue(entry) }
        #expect(queue.drain() == [a, b, c])
        #expect(queue.isEmpty && queue.head == nil)
    }
}
