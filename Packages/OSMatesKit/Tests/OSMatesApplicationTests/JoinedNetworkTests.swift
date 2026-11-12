import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite(.timeLimit(.minutes(1))) struct JoinedNetworkTests {
    @Test func aJoinOnTheSameLeaseKeepsTheNetworkAndStartsANewInterface() async throws {
        let networks = FakeJoinedNetworks()
        let joined = networks.joined()
        for lease in [nil, NetworkLease(networkName: "lab")] {
            let first = try await joined.join(lease: lease) { try networks.start(on: $0) }
            let again = try await joined.join(lease: lease) { try networks.start(on: $0) }
            #expect(again.network === first.network)
            #expect(again.interface.network === first.network)
        }
        #expect(networks.made.count == 2)
        #expect(networks.started == 4)
    }

    @Test func aChangedLeaseTakesANewNetwork() async throws {
        let networks = FakeJoinedNetworks()
        let joined = networks.joined()
        let (before, after) = (NetworkLease(networkName: "lab"), NetworkLease(networkName: "lab"))
        let first = try await joined.join(lease: before) { try networks.start(on: $0) }
        let moved = try await joined.join(lease: after) { try networks.start(on: $0) }
        #expect(moved.network !== first.network)
        #expect(moved.network.lease == after)
        let again = try await joined.join(lease: after) { try networks.start(on: $0) }
        #expect(again.network === moved.network)
    }

    // A VPN turned on or off moves the Mac's uplink, and the network a run made for the old one goes.
    @Test func aNewUplinkTakesANewNetworkMadeForIt() async throws {
        let networks = FakeJoinedNetworks()
        let joined = networks.joined()
        let tunnel = NetworkUplink.tunnel(interface: "utun4", mtu: 1420)
        let first = try await joined.join(lease: nil) { try networks.start(on: $0) }
        let through = try await joined.join(lease: nil, uplink: tunnel) { try networks.start(on: $0) }
        #expect(through.network !== first.network)
        #expect(through.network.uplink == tunnel)
        let again = try await joined.join(lease: nil, uplink: tunnel) { try networks.start(on: $0) }
        #expect(again.network === through.network)
        let back = try await joined.join(lease: nil) { try networks.start(on: $0) }
        #expect(back.network !== through.network && back.network.uplink == .default)
        #expect(networks.made.count == 3)
    }

    @Test func aNetworkThatStartsNoInterfaceIsReplaced() async throws {
        let networks = FakeJoinedNetworks()
        let joined = networks.joined()
        let first = try await joined.join(lease: nil) { try networks.start(on: $0) }
        networks.refuseInterfaces(on: first.network)
        let replaced = try await joined.join(lease: nil) { try networks.start(on: $0) }
        #expect(replaced.network !== first.network)
        #expect(networks.heardRefusals == [first.network.number])
        let again = try await joined.join(lease: nil) { try networks.start(on: $0) }
        #expect(again.network === replaced.network)
    }

    @Test func aJoinThatGetsNoNetworkKeepsTheOneBefore() async throws {
        let networks = FakeJoinedNetworks()
        let joined = networks.joined()
        let first = try await joined.join(lease: nil) { try networks.start(on: $0) }
        networks.refuseInterfaces(on: first.network)
        networks.failToMake(true)
        await #expect(throws: FakeJoinedNetworks.MakeFailed.self) {
            _ = try await joined.join(lease: nil) { try networks.start(on: $0) }
        }
        networks.failToMake(false)
        let next = try await joined.join(lease: nil) { try networks.start(on: $0) }
        #expect(next.network !== first.network)
        #expect(networks.heardRefusals == [first.network.number, first.network.number])
    }
}
