import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesApplication

// ADR-0104, ADR-0164: the line of starts and installations, first in, first out within each limit.
@Suite struct StartLineTests {
    let a = StartLine.Entry(
        id: VirtualMachineID(), name: "mac3", kind: .start(StartOptions(queue: true)), isMacOS: true)
    let b = StartLine.Entry(id: VirtualMachineID(), name: "mac4", kind: .installation, isMacOS: true)
    let c = StartLine.Entry(
        id: VirtualMachineID(), name: "mac5", kind: .start(StartOptions(queue: true)), isMacOS: true)
    let dev = StartLine.Entry(
        id: VirtualMachineID(), name: "dev", kind: .start(StartOptions(queue: true)), isMacOS: false)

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
        #expect(queue.place(of: c.id, in: .macOS) == 2)
        #expect(queue.wait(for: c.id, in: .macOS, running: ["mac1", "mac2"])?.place == 2)
        #expect(queue.wait(for: b.id, in: .macOS, running: []) == nil)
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

    // A macOS start needs both limits, any other the edition's only.
    @Test func aLinuxStartIsCountedInTheEditionsLineOnly() {
        var queue = StartLine()
        for entry in [a, dev, c] { queue.enqueue(entry) }
        #expect(queue.place(of: dev.id, in: .edition) == 2)
        #expect(queue.place(of: dev.id, in: .macOS) == nil)
        #expect(queue.place(of: c.id, in: .macOS) == 2 && queue.place(of: c.id, in: .edition) == 3)
        #expect(queue.waiting(for: .macOS, besides: a.id).map(\.name) == ["mac5"])
        #expect(queue.waiting(for: .edition, besides: nil).map(\.name) == ["mac3", "dev", "mac5"])
    }

    @Test func theFirstEntryEveryLimitItNeedsHasRoomForGoes() {
        var queue = StartLine()
        for entry in [a, dev, c] { queue.enqueue(entry) }
        #expect(queue.next(room: [.macOS: 0, .edition: 1]) == dev, "a Linux start goes past a macOS one that waits")
        #expect(queue.next(room: [.macOS: 1, .edition: 1]) == a)
        #expect(queue.next(room: [.macOS: 1, .edition: 0]) == nil)
        #expect(queue.next(room: [.macOS: 0]) == dev, "with no edition's limit, only the framework's binds")
    }

    @Test func eachEntryWaitsForTheFirstLimitWithoutRoom() {
        var queue = StartLine()
        for entry in [a, dev, c] { queue.enqueue(entry) }
        queue.noteWaits(room: [.macOS: 1, .edition: 1])
        #expect(queue.entries.map(\.waitsFor) == [.macOS, .edition, .macOS])
        queue.noteWaits(room: [.macOS: 2, .edition: 0])
        #expect(queue.entries.map(\.waitsFor) == [.edition, .edition, .edition])
        #expect(
            queue.wait(for: dev.id, in: .edition, running: ["web", "db"])?.description
                == "Waiting for web or db to stop: OSMates Free runs two machines at once, second in line")
    }
}
