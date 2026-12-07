import OSMatesDomain
import OSMatesVmnet
import Testing

// A run's networks of its own follow the uplink, and a link that takes the network's MTU takes the Mac's internet route's
// below 1500 and keeps the first one's (ADR-0078 point 12, amended).
@Suite struct RunNetworkSpecsTests {
    static let nat = NetworkSpec(name: "nat")
    static let vpn = NetworkUplink.tunnel(interface: "utun4")

    // A Mac on PPPoE, whose default route has MTU 1492: vmnet's NAT returns no fragmentation-needed, so the guest's
    // link has to start at the route's MTU.
    @Test func aDirectRunOnALowMTUDefaultRouteTakesIt() {
        let runs = RunNetworkSpecs()

        #expect(
            runs.spec(Self.nat, for: .default, link: .networkMTU(route: 1492)) == NetworkSpec(name: "nat", mtu: 1492))
    }

    @Test func aDirectRunKeepsItsFirstNetworksMTU() {
        let runs = RunNetworkSpecs()

        #expect(
            runs.spec(Self.nat, for: Self.vpn, link: .networkMTU(route: 1420))
                == NetworkSpec(name: "nat", externalInterface: "utun4", mtu: 1420))
        #expect(
            runs.spec(Self.nat, for: .default, link: .networkMTU(route: 1500)) == NetworkSpec(name: "nat", mtu: 1420))
        #expect(
            runs.spec(Self.nat, for: .tunnel(interface: "utun5"), link: .networkMTU(route: 1280))
                == NetworkSpec(name: "nat", externalInterface: "utun5", mtu: 1420))
    }

    @Test func aRunThatStartedAt1500StaysThere() {
        for first in [1500, 16384, nil] {
            let runs = RunNetworkSpecs()

            #expect(runs.spec(Self.nat, for: .default, link: .networkMTU(route: first)) == Self.nat)
            #expect(
                runs.spec(Self.nat, for: Self.vpn, link: .networkMTU(route: 1420))
                    == NetworkSpec(name: "nat", externalInterface: "utun4"))
        }
    }

    // An engine's device and a filtered run's file handle stay at 1500, and the filter clamps TCP instead.
    @Test func aLinkThatKeeps1500TakesNoMTU() {
        let runs = RunNetworkSpecs()

        #expect(
            runs.spec(Self.nat, for: Self.vpn, link: .fixedMTU) == NetworkSpec(name: "nat", externalInterface: "utun4"))
        #expect(runs.spec(Self.nat, for: .default, link: .fixedMTU) == Self.nat)
    }

    @Test func aNetworkThatDoesNotFollowIsMadeAsAsked() {
        let runs = RunNetworkSpecs()
        let hostOnly = NetworkSpec(name: "lab", mode: .hostOnly)
        let named = NetworkSpec(name: "x", externalInterface: "en1")

        #expect(runs.spec(hostOnly, for: Self.vpn, link: .networkMTU(route: 1492)) == hostOnly)
        #expect(runs.spec(named, for: Self.vpn, link: .networkMTU(route: 1492)) == named)
    }
}
