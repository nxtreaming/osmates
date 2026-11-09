import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesEgress

// A join's new port on the network the run kept, as the engine's join after a wake makes one (ADR-0086 point 2).
@Suite(.timeLimit(.minutes(1))) struct JoinedNetworkFilterTests {
    static let policy = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("0.0.0.0/0")])

    static func network(_ joined: FakeJoinedNetworks.Network) -> EgressFilter.Network {
        var network = TestFrames.network
        network.identity = joined
        return network
    }

    static func write(_ frame: [UInt8], to port: FrameLink) {
        frame.withUnsafeBytes { port.write([$0]) }
    }

    static func read(_ port: FrameLink) -> Int {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 65550, alignment: 1)
        defer { buffer.deallocate() }
        return port.read([buffer]).count
    }

    // Windows renews after its link comes back: broadcast, from its address, with that address in ciaddr.
    static let renewal = TestFrames.dhcpRequest(
        from: TestFrames.guest4, to: .v4(0xFFFF_FFFF), destinationMAC: .broadcast, transactionID: 7)

    @Test func aJoinOnTheKeptNetworkKeepsTheLeaseAndTheRenewalPasses() async throws {
        let networks = FakeJoinedNetworks()
        let joined = networks.joined()
        let first = try await joined.join(lease: nil) { try networks.start(on: $0) }
        let rig = FilterRig(policy: Self.policy, network: Self.network(first.network))
        rig.lease()
        let again = try await joined.join(lease: nil) { try networks.start(on: $0) }
        let upstream = FakeLink()
        let made = rig.filter.port(network: Self.network(again.network), upstream: upstream.link)
        made.activate()
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == 0xC0A8_4102)
        #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == TestFrames.macMAC)
        Self.write(Self.renewal, to: made.link)
        #expect(upstream.frames == [Self.renewal])
        upstream.queue(TestFrames.dhcp(type: 5, address: 0xC0A8_4102, transactionID: 7))
        #expect(Self.read(made.link) == 1)
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == 0xC0A8_4102)
        let traffic = TestFrames.tcp(to: EgressFilterTests.remote4, TestFrames.TCP())
        Self.write(traffic, to: made.link)
        #expect(upstream.frames.last == traffic)
    }

    @Test func aJoinOnANewLeaseLearnsTheGuestAgain() async throws {
        let networks = FakeJoinedNetworks()
        let joined = networks.joined()
        let first = try await joined.join(lease: NetworkLease(networkName: "lab")) { try networks.start(on: $0) }
        let rig = FilterRig(policy: Self.policy, network: Self.network(first.network))
        rig.lease()
        let moved = try await joined.join(lease: NetworkLease(networkName: "lab")) { try networks.start(on: $0) }
        #expect(moved.network !== first.network)
        let upstream = FakeLink()
        let made = rig.filter.port(network: Self.network(moved.network), upstream: upstream.link)
        made.activate()
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil)
        Self.write(Self.renewal, to: made.link)
        #expect(upstream.frames.isEmpty, "a renewal from the old lease stays refused on a new network")
        let bootstrap = TestFrames.dhcpRequest(
            from: .v4(0), to: .v4(0xFFFF_FFFF), destinationMAC: .broadcast, transactionID: 8)
        Self.write(bootstrap, to: made.link)
        #expect(upstream.frames == [bootstrap])
    }
}
