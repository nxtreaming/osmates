import Foundation
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesVirtualization

// A device setter that records what the link puts on the device, in order (ADR-0086 decision 2). The link waits on
// a clock the test moves.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct NetworkLinkTests {
    let clock = ManualClock()

    final class Attachment {
        let network: String
        let number: Int

        init(network: String, number: Int) {
            self.network = network
            self.number = number
        }
    }

    // What the link put on the device, and how many attachments its bindings made: a make and its assign run in one
    // turn of the main actor.
    final class Device {
        var assigned: [Attachment?] = []
        var made = 0
        var current: Attachment? { assigned.last ?? nil }
    }

    static func binding(_ network: String, cycles: Bool = true, for device: Device? = nil)
        -> NetworkLink<Attachment>.Binding
    {
        var made = 0
        return NetworkLink<Attachment>.Binding(
            make: {
                made += 1
                device?.made += 1
                return (Attachment(network: network, number: made), nil)
            }, cyclesOnRestore: cycles)
    }

    func link(_ device: Device, network: String = "first", cycles: Bool = true) -> NetworkLink<Attachment> {
        NetworkLink(binding: Self.binding(network, cycles: cycles, for: device), retained: nil, clock: clock) {
            device.assigned.append($0)
        }
    }

    static let interval = Duration.milliseconds(50)

    @Test func aDetachedRestoreOnASharedNetworkIsNotCycled() async throws {
        let device = Device()
        let link = link(device)
        link.detach()
        link.cycle(after: Self.interval)
        #expect(clock.sleepers == 0, "nothing waits to cycle")
        clock.advance(by: Self.interval * 4)
        #expect(device.assigned.count == 1)
        #expect(device.current == nil)
    }

    @Test func aDetachDuringALinkCycleStaysDetached() async throws {
        let device = Device()
        let link = link(device)
        link.cycle(after: Self.interval)
        try await eventually { clock.sleepers == 1 }
        link.detach()
        #expect(clock.sleepers == 0, "the detach ended the cycle's wait")
        clock.advance(by: Self.interval * 4)
        #expect(device.current == nil)
        #expect(device.assigned.allSatisfy { $0 == nil })
    }

    @Test func aDetachDuringARejoinStaysDetachedWithTheNewBinding() async throws {
        let device = Device()
        let link = link(device)
        let rejoin = Task {
            await link.rejoin(
                Self.binding("second"), attachment: (Attachment(network: "second", number: 0), nil),
                after: Self.interval)
        }
        try await eventually { clock.sleepers == 1 }
        link.detach()
        clock.advance(by: Self.interval)
        await rejoin.value
        #expect(device.current == nil)
        await link.attach()
        #expect(device.current?.network == "second")
    }

    @Test func attachAfterARejoinUsesTheNewBinding() async {
        let device = Device()
        let link = link(device)
        link.detach()
        await link.rejoin(
            Self.binding("second"), attachment: (Attachment(network: "second", number: 0), nil), after: Self.interval)
        #expect(device.current == nil)
        await link.attach()
        #expect(device.current?.network == "second")
    }

    // A run that left osmatesd's network for it to be made again keeps nothing of it and puts no attachment back,
    // until the rejoin with the new network's binding (ADR-0078, amended 2026-12-08).
    @Test func aLeftLinkTakesOnlyTheNextRejoinsNetwork() async throws {
        let device = Device()
        let link = link(device)
        link.cycle(after: Self.interval)
        try await eventually { clock.sleepers == 1 }
        link.leave()
        #expect(clock.sleepers == 0, "the leave ended the cycle's wait")
        #expect(device.current == nil)
        link.cycle(after: Self.interval)
        clock.advance(by: Self.interval * 4)
        #expect(device.made == 0 && device.current == nil, "the old network's binding is gone")

        let rejoin = Task {
            await link.rejoin(
                Self.binding("second"), attachment: (Attachment(network: "second", number: 0), nil),
                after: Self.interval)
        }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: Self.interval)
        await rejoin.value
        #expect(device.current?.network == "second")
    }

    @Test func aDetachedRunThatLeftStaysDetachedOnTheNewNetwork() async {
        let device = Device()
        let link = link(device)
        link.detach()
        link.leave()
        await link.rejoin(
            Self.binding("second"), attachment: (Attachment(network: "second", number: 0), nil), after: Self.interval)
        #expect(device.current == nil)
        await link.attach()
        #expect(device.current?.network == "second")
    }

    @Test func anOlderGenerationNeverAssigns() async throws {
        let device = Device()
        let link = link(device)
        link.cycle(after: Self.interval * 2)
        link.cycle(after: Self.interval)
        try await eventually { clock.sleepers == 2 }
        clock.advance(by: Self.interval)
        try await eventually { device.made == 1 }
        #expect(device.assigned.compactMap { $0 }.count == 1)
        // Past the older cycle's interval: its make ran, and it assigned nothing.
        clock.advance(by: Self.interval)
        try await eventually { device.made == 2 }
        let attached = device.assigned.compactMap { $0 }
        #expect(attached.count == 1)
    }

    @Test func aDeliberateDetachIsNotNetworkLost() async {
        let device = Device()
        let link = link(device)
        #expect(link.losesNetworkOnDisconnect)
        link.detach()
        #expect(!link.losesNetworkOnDisconnect)
        await link.attach()
        #expect(link.losesNetworkOnDisconnect)
    }

    @Test func aNATRestoreStillDoesNotCycle() async throws {
        let device = Device()
        let link = link(device, network: "nat", cycles: false)
        link.cycle(after: Self.interval)
        #expect(clock.sleepers == 0, "nothing waits to cycle")
        clock.advance(by: Self.interval * 3)
        #expect(device.assigned.isEmpty)
    }

    // What keeps an attachment working, as the filter's socket pair and port, which a test can watch go, and which
    // says when the device took its attachment.
    @MainActor final class Keeper: NetworkAttachmentKeeper {
        let name: String
        let current: Current

        init(_ name: String, current: Current) {
            self.name = name
            self.current = current
        }

        func attached() {
            current.name = name
        }
    }

    // The keeper whose attachment the device took last, as the filter's current port.
    @MainActor final class Current {
        var name: String?
    }

    // A binding whose makes wait until the test lets them through, in the order it chooses. A make that returned has
    // had its assign, in the same turn of the main actor.
    @MainActor final class HeldMakes {
        var made = 0
        var returned = 0
        var waiting: [CheckedContinuation<Void, Never>] = []

        func binding(current: Current) -> NetworkLink<Attachment>.Binding {
            NetworkLink<Attachment>.Binding(
                make: { [self] in
                    made += 1
                    let number = made
                    await withCheckedContinuation { waiting.append($0) }
                    returned += 1
                    return (Attachment(network: "made", number: number), Keeper("made \(number)", current: current))
                }, cyclesOnRestore: true)
        }

        func release() {
            let next = waiting.removeFirst()
            next.resume()
        }
    }

    // The relay of the device's first attachment stops once a cycle or an attach puts another on: the link alone
    // keeps it.
    @Test func letsTheFirstRetainedObjectGoAfterACycleAndAnAttach() async throws {
        let device = Device()
        let current = Current()
        weak var first: Keeper?
        var link: NetworkLink<Attachment>?
        do {
            let keeper = Keeper("first", current: current)
            first = keeper
            link = NetworkLink(binding: Self.binding("first"), retained: keeper, clock: clock) {
                device.assigned.append($0)
            }
        }
        #expect(current.name == "first" && first != nil, "the configuration's attachment is the device's")
        link?.cycle(after: Self.interval)
        #expect(first == nil, "gone with its attachment")

        weak var second: Keeper?
        do {
            let keeper = Keeper("second", current: current)
            second = keeper
            await link?.rejoin(
                Self.binding("second"), attachment: (Attachment(network: "second", number: 0), keeper), after: .zero)
        }
        #expect(current.name == "second" && second != nil)
        link?.detach()
        #expect(second == nil, "a detach lets it go too")
        await link?.attach()
        #expect(device.current?.network == "second")
    }

    // A cycle's make that finishes after a rejoin's binding went on assigns nothing and never takes the filter; the
    // rejoin's stays current.
    @Test func aLateMakeNeverTakesTheFilter() async throws {
        let device = Device()
        let current = Current()
        let makes = HeldMakes()
        let link = NetworkLink(binding: makes.binding(current: current), retained: nil, clock: clock) {
            device.assigned.append($0)
        }
        link.cycle(after: .zero)
        try await eventually { !makes.waiting.isEmpty }
        #expect(makes.waiting.count == 1, "the cycle's make waits")
        let rejoined = Keeper("rejoined", current: current)
        await link.rejoin(
            makes.binding(current: current), attachment: (Attachment(network: "rejoined", number: 0), rejoined),
            after: .zero)
        #expect(current.name == "rejoined")
        makes.release()
        try await eventually { makes.returned == 1 }
        #expect(current.name == "rejoined", "the late make's port never became current")
        #expect(device.current?.network == "rejoined")
    }

    // The machine stopped while a join and a cycle waited, and an attach comes after.
    @Test func nothingAssignsOnceTheRunEnded() async throws {
        let current = Current()
        let makes = HeldMakes()
        let joining = Device()
        let link = NetworkLink(binding: makes.binding(current: current), retained: nil, clock: clock) {
            joining.assigned.append($0)
        }
        let rejoin = Task {
            await link.rejoin(
                makes.binding(current: current),
                attachment: (Attachment(network: "joined", number: 0), Keeper("joined", current: current)),
                after: Self.interval)
        }
        try await eventually { clock.sleepers == 1 }
        link.end()
        clock.advance(by: Self.interval)
        await rejoin.value
        #expect(current.name == nil, "the join's port never took the filter")
        #expect(joining.current == nil)

        let cycling = Device()
        let cycled = NetworkLink(binding: makes.binding(current: current), retained: nil, clock: clock) {
            cycling.assigned.append($0)
        }
        cycled.cycle(after: .zero)
        try await eventually { !makes.waiting.isEmpty }
        cycled.end()
        makes.release()
        try await eventually { makes.returned == 1 }
        #expect(current.name == nil, "nor the cycle's")
        #expect(cycling.current == nil)

        let attaching = Device()
        let detached = self.link(attaching)
        detached.detach()
        detached.end()
        await detached.attach()
        #expect(attaching.current == nil)
    }
}
