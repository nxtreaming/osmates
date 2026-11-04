import Foundation
import Testing

@testable import OSMatesVirtualization

// A device setter that records what the link puts on the device, in order (ADR-0086 decision 2).
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct NetworkLinkTests {
    final class Attachment {
        let network: String
        let number: Int

        init(network: String, number: Int) {
            self.network = network
            self.number = number
        }
    }

    final class Device {
        var assigned: [Attachment?] = []
        var current: Attachment? { assigned.last ?? nil }
    }

    static func binding(_ network: String, cycles: Bool = true) -> NetworkLink<Attachment>.Binding {
        var made = 0
        return NetworkLink<Attachment>.Binding(
            make: {
                made += 1
                return (Attachment(network: network, number: made), nil)
            }, cyclesOnRestore: cycles)
    }

    static func link(_ device: Device, network: String = "first", cycles: Bool = true) -> NetworkLink<Attachment> {
        NetworkLink(binding: binding(network, cycles: cycles), retained: nil) { device.assigned.append($0) }
    }

    static let interval = Duration.milliseconds(50)

    @Test func aDetachedRestoreOnASharedNetworkIsNotCycled() async throws {
        let device = Device()
        let link = Self.link(device)
        link.detach()
        link.cycle(after: Self.interval)
        try await Task.sleep(for: Self.interval * 4)
        #expect(device.assigned.count == 1)
        #expect(device.current == nil)
    }

    @Test func aDetachDuringALinkCycleStaysDetached() async throws {
        let device = Device()
        let link = Self.link(device)
        link.cycle(after: Self.interval)
        link.detach()
        try await Task.sleep(for: Self.interval * 4)
        #expect(device.current == nil)
        #expect(device.assigned.allSatisfy { $0 == nil })
    }

    @Test func aDetachDuringARejoinStaysDetachedWithTheNewBinding() async throws {
        let device = Device()
        let link = Self.link(device)
        let rejoin = Task {
            await link.rejoin(
                Self.binding("second"), attachment: (Attachment(network: "second", number: 0), nil),
                after: Self.interval)
        }
        try await Task.sleep(for: Self.interval / 5)
        link.detach()
        await rejoin.value
        #expect(device.current == nil)
        await link.attach()
        #expect(device.current?.network == "second")
    }

    @Test func attachAfterARejoinUsesTheNewBinding() async {
        let device = Device()
        let link = Self.link(device)
        link.detach()
        await link.rejoin(
            Self.binding("second"), attachment: (Attachment(network: "second", number: 0), nil), after: Self.interval)
        #expect(device.current == nil)
        await link.attach()
        #expect(device.current?.network == "second")
    }

    @Test func anOlderGenerationNeverAssigns() async throws {
        let device = Device()
        let link = Self.link(device)
        link.cycle(after: Self.interval * 2)
        link.cycle(after: Self.interval)
        for _ in 0..<200 where device.assigned.compactMap({ $0 }).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Past the older cycle's interval, which would have assigned by now.
        try await Task.sleep(for: Self.interval * 3)
        let attached = device.assigned.compactMap { $0 }
        #expect(attached.count == 1)
    }

    @Test func aDeliberateDetachIsNotNetworkLost() async {
        let device = Device()
        let link = Self.link(device)
        #expect(link.losesNetworkOnDisconnect)
        link.detach()
        #expect(!link.losesNetworkOnDisconnect)
        await link.attach()
        #expect(link.losesNetworkOnDisconnect)
    }

    @Test func aNATRestoreStillDoesNotCycle() async throws {
        let device = Device()
        let link = Self.link(device, network: "nat", cycles: false)
        link.cycle(after: Self.interval)
        try await Task.sleep(for: Self.interval * 3)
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

    // A binding whose makes wait until the test lets them through, in the order it chooses.
    @MainActor final class HeldMakes {
        var made = 0
        var waiting: [CheckedContinuation<Void, Never>] = []

        func binding(current: Current) -> NetworkLink<Attachment>.Binding {
            NetworkLink<Attachment>.Binding(
                make: { [self] in
                    made += 1
                    let number = made
                    await withCheckedContinuation { waiting.append($0) }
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
            link = NetworkLink(binding: Self.binding("first"), retained: keeper) { device.assigned.append($0) }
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
        let link = NetworkLink(binding: makes.binding(current: current), retained: nil) { device.assigned.append($0) }
        link.cycle(after: .zero)
        for _ in 0..<200 where makes.waiting.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(makes.waiting.count == 1, "the cycle's make waits")
        let rejoined = Keeper("rejoined", current: current)
        await link.rejoin(
            makes.binding(current: current), attachment: (Attachment(network: "rejoined", number: 0), rejoined),
            after: .zero)
        #expect(current.name == "rejoined")
        makes.release()
        for _ in 0..<200 where makes.made < 2 && device.assigned.count < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: Self.interval)
        #expect(current.name == "rejoined", "the late make's port never became current")
        #expect(device.current?.network == "rejoined")
    }

    // The machine stopped while a join and a cycle waited, and an attach comes after.
    @Test func nothingAssignsOnceTheRunEnded() async throws {
        let current = Current()
        let makes = HeldMakes()
        let joining = Device()
        let link = NetworkLink(binding: makes.binding(current: current), retained: nil) { joining.assigned.append($0) }
        let rejoin = Task {
            await link.rejoin(
                makes.binding(current: current),
                attachment: (Attachment(network: "joined", number: 0), Keeper("joined", current: current)),
                after: Self.interval)
        }
        try await Task.sleep(for: Self.interval / 5)
        link.end()
        await rejoin.value
        #expect(current.name == nil, "the join's port never took the filter")
        #expect(joining.current == nil)

        let cycling = Device()
        let cycled = NetworkLink(binding: makes.binding(current: current), retained: nil) {
            cycling.assigned.append($0)
        }
        cycled.cycle(after: .zero)
        for _ in 0..<200 where makes.waiting.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        cycled.end()
        makes.release()
        try await Task.sleep(for: Self.interval)
        #expect(current.name == nil, "nor the cycle's")
        #expect(cycling.current == nil)

        let attaching = Device()
        let detached = Self.link(attaching)
        detached.detach()
        detached.end()
        await detached.attach()
        #expect(attaching.current == nil)
    }
}
