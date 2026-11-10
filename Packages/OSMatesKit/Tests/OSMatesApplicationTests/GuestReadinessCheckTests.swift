import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesApplication

@Suite struct GuestReadinessCheckTests {
    let en1 = HostRoute(interface: "en1", isTunnel: false)
    let utun4 = HostRoute(interface: "utun4", isTunnel: true)
    let lo0 = HostRoute(interface: "lo0", isTunnel: false)
    let address = [GuestAddress(interface: "eth0", address: "192.168.64.2")]
    let answered = [NameLookup(server: "192.168.64.1", outcome: .answered, rcode: 0)]

    func ip(_ text: String) -> IPv4Address { IPv4Address(text) ?? IPv4Address(0) }

    func probes(_ targets: [IPv4Address], _ outcome: NetworkProbe.Outcome) -> [NetworkProbe] {
        targets.map { NetworkProbe(target: "\($0):53", outcome: outcome) }
    }

    @Test func targetsTheMacsNameServersOnItsWayToTheInternet() {
        let routes: [IPv4Address: HostRoute] = [ip("10.0.0.53"): utun4, ip("127.0.0.1"): lo0]
        let route: (IPv4Address) -> HostRoute? = { routes[$0] ?? self.en1 }
        let servers = [ip("192.168.1.1"), ip("8.8.8.8"), ip("10.0.0.53"), ip("127.0.0.1")]
        #expect(
            GuestReadinessCheck.targets(servers: servers, internet: en1, route: route) == [
                ip("192.168.1.1"), ip("8.8.8.8"),
            ])
        #expect(GuestReadinessCheck.targets(servers: servers, internet: nil, route: route).isEmpty)
    }

    func verdict(
        addresses: [GuestAddress]? = nil, internet: HostRoute?, servers: [IPv4Address], targets: [IPv4Address],
        probes: [NetworkProbe] = [], lookups: [NameLookup]? = nil,
        route: @escaping (IPv4Address) -> HostRoute? = { _ in nil }
    ) -> GuestNetwork {
        GuestReadinessCheck.network(
            addresses: addresses ?? address, internet: internet, servers: servers, targets: targets,
            check: NetworkCheck(probes: probes, lookups: lookups ?? answered), route: route)
    }

    @Test func noAddressComesFirst() {
        #expect(verdict(addresses: [], internet: en1, servers: [], targets: []) == .noAddress)
        let linkLocal = [GuestAddress(interface: "eth0", address: "169.254.3.4")]
        #expect(verdict(addresses: linkLocal, internet: en1, servers: [], targets: []) == .noAddress)
    }

    @Test func aMacWithoutARouteIsolatesItsGuests() {
        #expect(
            verdict(internet: nil, servers: [], targets: [])
                == .isolated(reason: "the Mac is not connected to a network"))
    }

    @Test func silentTargetsIsolateTheGuestAndNameTheInterface() {
        let targets = [ip("8.8.8.8")]
        guard
            case .isolated(let tunnel) = verdict(
                internet: utun4, servers: targets, targets: targets, probes: probes(targets, .timedOut))
        else {
            Issue.record("not isolated")
            return
        }
        #expect(tunnel.contains("utun4, a tunnel such as a VPN"))
        guard
            case .isolated(let wire) = verdict(
                internet: en1, servers: targets, targets: targets, probes: probes(targets, .unreachable))
        else {
            Issue.record("not isolated")
            return
        }
        #expect(wire.contains("en1") && !wire.contains("tunnel"))
    }

    // One target that answers is enough.
    @Test func oneReachedTargetConnectsTheGuest() {
        let targets = [ip("8.8.8.8"), ip("1.1.1.1")]
        let mixed = [
            NetworkProbe(target: "8.8.8.8:53", outcome: .connected),
            NetworkProbe(target: "1.1.1.1:53", outcome: .timedOut),
        ]
        #expect(verdict(internet: en1, servers: targets, targets: targets, probes: mixed) == .connected)
        #expect(
            verdict(internet: en1, servers: targets, targets: targets, probes: mixed.reversed()) == .connected)
    }

    @Test func aRefusedConnectionStillReachedTheServer() {
        let targets = [ip("8.8.8.8")]
        #expect(
            verdict(internet: en1, servers: targets, targets: targets, probes: probes(targets, .refused)) == .connected)
    }

    @Test func unansweredLookupsAreNoDNS() {
        let targets = [ip("8.8.8.8")]
        let silent = [
            NameLookup(server: "192.168.64.1", outcome: .timedOut),
            NameLookup(server: "10.0.0.2", outcome: .failed, rcode: 2),
        ]
        guard
            case .noDNS(let reason) = verdict(
                internet: en1, servers: targets, targets: targets, probes: probes(targets, .connected), lookups: silent)
        else {
            Issue.record("not noDNS")
            return
        }
        #expect(reason.contains("192.168.64.1 did not answer") && reason.contains("10.0.0.2 failed (response code 2)"))
        #expect(
            verdict(internet: en1, servers: targets, targets: targets, probes: probes(targets, .connected), lookups: [])
                == .noDNS(reason: "the guest has no name server"))
    }

    @Test func noTargetBehindATunnelIsUnchecked() {
        #expect(verdict(internet: utun4, servers: [], targets: []) == .tunnelUnchecked(interface: "utun4"))
        let behind = verdict(internet: en1, servers: [ip("10.0.0.53")], targets: [], route: { _ in self.utun4 })
        #expect(behind == .unchecked(reason: "the Mac's name servers are behind utun4, a tunnel such as a VPN"))
        #expect(!behind.warns)
        #expect(verdict(internet: en1, servers: [], targets: []) == .unchecked(reason: "the Mac has no name server"))
    }

    @Test func readsTheClockAgainstTheRoundTrip() {
        let sent = Date(timeIntervalSince1970: 1_000)
        let received = sent.addingTimeInterval(0.010)
        let middle = sent.addingTimeInterval(0.005)
        #expect(
            GuestReadinessCheck.clock(
                guestTime: middle.addingTimeInterval(0.3), sentAt: sent, receivedAt: received, setError: nil)
                == .synced(offset: .milliseconds(300)))
        guard
            case .drifted(Milliseconds(2500), _, nil) = GuestReadinessCheck.clock(
                guestTime: middle.addingTimeInterval(2.5), sentAt: sent, receivedAt: received, setError: nil)
        else {
            Issue.record("not drifted")
            return
        }
        let slow = sent.addingTimeInterval(3)
        guard
            case .synced = GuestReadinessCheck.clock(
                guestTime: sent.addingTimeInterval(1.5 + 1.4), sentAt: sent, receivedAt: slow, setError: nil)
        else {
            Issue.record("a slow round trip leaves 1.4 s within what it cannot tell")
            return
        }
        // The agent's error stays apart from OSMates' reason (ADR-0102).
        let failed = GuestReadinessCheck.clock(
            guestTime: middle, sentAt: sent, receivedAt: received, setError: "permission denied")
        #expect(
            failed == .drifted(offset: .milliseconds(0), reason: "it could not be set", setError: "permission denied"))
        #expect(failed.text.pieces.last == .guest("permission denied"))
    }
}
