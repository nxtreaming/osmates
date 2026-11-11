import OSMatesDomain
import OSMatesVmnet
import Testing

// A run's networks of its own follow the uplink, and a link that takes the network's MTU keeps the first one's
// (ADR-0078 point 12, amended).
@Suite struct RunNetworkSpecsTests {
    static let nat = NetworkSpec(name: "nat")
    static let vpn = NetworkUplink.tunnel(interface: "utun4", mtu: 1420)

    @Test func aDirectRunKeepsItsFirstNetworksMTU() {
        let runs = RunNetworkSpecs()

        #expect(
            runs.spec(Self.nat, for: Self.vpn, carriesMTU: true)
                == NetworkSpec(name: "nat", externalInterface: "utun4", mtu: 1420))
        #expect(runs.spec(Self.nat, for: .default, carriesMTU: true) == NetworkSpec(name: "nat", mtu: 1420))
        #expect(
            runs.spec(Self.nat, for: .tunnel(interface: "utun5", mtu: 1280), carriesMTU: true)
                == NetworkSpec(name: "nat", externalInterface: "utun5", mtu: 1420))
    }

    @Test func aRunThatStartedOnTheDefaultRouteStaysAt1500() {
        let runs = RunNetworkSpecs()

        #expect(runs.spec(Self.nat, for: .default, carriesMTU: true) == Self.nat)
        #expect(
            runs.spec(Self.nat, for: Self.vpn, carriesMTU: true) == NetworkSpec(name: "nat", externalInterface: "utun4")
        )
    }

    // An engine's device and a filtered run's file handle stay at 1500, and the filter clamps TCP instead.
    @Test func aLinkThatKeeps1500TakesNoMTU() {
        let runs = RunNetworkSpecs()

        #expect(
            runs.spec(Self.nat, for: Self.vpn, carriesMTU: false)
                == NetworkSpec(name: "nat", externalInterface: "utun4"))
        #expect(runs.spec(Self.nat, for: .default, carriesMTU: false) == Self.nat)
    }

    @Test func aNetworkThatDoesNotFollowIsMadeAsAsked() {
        let runs = RunNetworkSpecs()
        let hostOnly = NetworkSpec(name: "lab", mode: .hostOnly)
        let named = NetworkSpec(name: "x", externalInterface: "utun2")

        #expect(runs.spec(hostOnly, for: Self.vpn, carriesMTU: true) == hostOnly)
        #expect(runs.spec(named, for: Self.vpn, carriesMTU: true) == named)
    }
}
