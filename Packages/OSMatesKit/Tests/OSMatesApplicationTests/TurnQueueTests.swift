import Foundation
import OSMatesApplication
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct TurnQueueTests {
    @Test func aFreeTurnIsTakenAtOnceAndAHeldOneIsNot() async {
        let turns = TurnQueue()
        #expect(!turns.isHeld)
        await turns.take()
        #expect(turns.isHeld)
        #expect(!turns.takeIfFree())
        turns.pass()
        #expect(!turns.isHeld)
        #expect(turns.takeIfFree())
        turns.pass()
    }

    @Test func callersTakeTheTurnInTheOrderTheyCame() async throws {
        let turns = TurnQueue()
        let order = Order<Int>()
        await turns.take()
        var callers: [Task<Void, Never>] = []
        for caller in 1...3 {
            callers.append(Task { await turns.run { order.append(caller) } })
            try await eventually { turns.waiting == caller }
        }

        turns.pass()

        for caller in callers {
            await caller.value
        }
        #expect(order.all == [1, 2, 3])
        #expect(!turns.isHeld)
    }

    // The turn goes on to the next caller after one whose body threw.
    @Test func aThrowingCallerPassesTheTurn() async throws {
        struct Failed: Error {}
        let turns = TurnQueue()
        await #expect(throws: Failed.self) {
            try await turns.run { throw Failed() }
        }
        #expect(!turns.isHeld)
        #expect(await turns.run { 1 } == 1)
    }

    // A cancelled caller keeps its place and finds itself cancelled once its turn comes; the caller behind it still
    // gets its turn after it.
    @Test func aCallerCancelledWhileItWaitsKeepsItsPlace() async throws {
        let turns = TurnQueue()
        let order = Order<String>()
        await turns.take()
        let cancelled = Task { await turns.run { order.append(Task.isCancelled ? "cancelled" : "first") } }
        try await eventually { turns.waiting == 1 }
        let next = Task { await turns.run { order.append("next") } }
        try await eventually { turns.waiting == 2 }

        cancelled.cancel()
        try await Task.sleep(for: .milliseconds(50))
        #expect(turns.waiting == 2, "the cancel takes no caller out of line")
        turns.pass()

        await cancelled.value
        await next.value
        #expect(order.all == ["cancelled", "next"])
        #expect(!turns.isHeld)
    }

    // Callers of one key go one at a time and in order, on the main actor's queue as they came; another key's caller
    // does not wait for them.
    @MainActor @Test func aKeysCallersGoInOrderAndOtherKeysAtOnce() async throws {
        let turns = KeyedTurnQueue<String>()
        let order = Order<Int>()
        await turns.take("a")
        await turns.take("b")
        turns.pass("b")
        let callers = (1...3).map { caller in
            Task { @MainActor in
                await turns.take("a")
                order.append(caller)
                await Task.yield()
                turns.pass("a")
            }
        }
        await Task.yield()
        #expect(order.all.isEmpty, "the key's turn is held")

        turns.pass("a")

        for caller in callers {
            await caller.value
        }
        #expect(order.all == [1, 2, 3])
        await turns.take("a")
        turns.pass("a")
    }

    func eventually(_ condition: () async -> Bool) async throws {
        for _ in 0..<500 where !(await condition()) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await condition())
    }

    final class Order<Item: Sendable>: Sendable {
        private let items = Mutex<[Item]>([])

        var all: [Item] { items.withLock { $0 } }

        func append(_ item: Item) {
            items.withLock { $0.append(item) }
        }
    }
}
