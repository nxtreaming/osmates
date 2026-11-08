import Foundation
import OSMatesDomain
import Testing

// Who the Device listener takes before TLS: never a machine's network (ADR-0151 point 2).
struct ListenerPeerTests {
    static func range(_ interface: String, _ text: String, loopback: Bool = false, pointToPoint: Bool = false)
        -> HostInterfaceRange
    {
        HostInterfaceRange(interface: interface, text, isLoopback: loopback, isPointToPoint: pointToPoint)!
    }

    // A Mac with VZ NAT on bridge100 and osmatesd's network on bridge101.
    static let host = [
        range("lo0", "127.0.0.1/8", loopback: true), range("lo0", "::1/128", loopback: true),
        range("en1", "192.168.110.188/24"), range("en1", "fe80::14de:6ae6:df1b:5aa2/64"),
        range("bridge0", "169.254.10.2/16"),
        range("utun4", "100.101.102.103/32", pointToPoint: true),
        range("utun4", "fd7a:115c:a1e0::1/128", pointToPoint: true),
        range("bridge100", "192.168.64.1/24"), range("bridge100", "fe80::d011:e5ff:fe21:ed64/64"),
        range("bridge100", "fdce:e8a2:d565:4818::1/64"),
        range("bridge101", "10.77.0.1/24"),
    ]
    static let services: Set<String> = ["en0", "en1", "bridge0"]
    static let filter = DevicePeerFilter.make(
        machineRanges: [IPRange("10.77.0.0/24")!], hostRanges: host, services: services)

    static func peer(_ remote: String, scope: String? = nil, local: String, on interface: String) -> DevicePeer {
        DevicePeer(remote: IPAddress(remote)!, remoteScope: scope, local: IPAddress(local), interface: interface)
    }

    @Test func machineNetworkPeersAndInterfacesCloseBeforeTLS() {
        #expect(Self.filter.interfaces == ["bridge100", "bridge101"])
        // A guest at the Mac's gateway, at its LAN address through NAT's bridge, and over IPv6 in each form.
        for refused in [
            Self.peer("192.168.64.2", local: "192.168.64.1", on: "bridge100"),
            Self.peer("192.168.64.2", local: "192.168.110.188", on: "en1"),
            Self.peer("10.77.0.5", local: "10.77.0.1", on: "bridge101"),
            Self.peer("fdce:e8a2:d565:4818::5", local: "fdce:e8a2:d565:4818::1", on: "bridge100"),
            Self.peer("fe80::5", scope: "bridge100", local: "fe80::d011:e5ff:fe21:ed64", on: "bridge100"),
            // Without loopback filtering, XNU accepts a guest's IPv6 to ::1 from any interface (ADR-0153).
            Self.peer("fe80::5", scope: "bridge100", local: "::1", on: "lo0"),
            Self.peer("fd00::5", local: "::1", on: "lo0"),
            Self.peer("::ffff:192.168.64.2", local: "::ffff:192.168.110.188", on: "en1"),
        ] {
            #expect(!Self.filter.admits(refused), "\(refused)")
        }
        // Unknown is closed: no local address or interface.
        #expect(!Self.filter.admits(DevicePeer(remote: IPAddress("192.168.110.20")!, local: nil, interface: "en1")))
    }

    @Test func aVPNInterfaceIsNotFiltered() {
        for admitted in [
            Self.peer("192.168.110.20", local: "192.168.110.188", on: "en1"),
            Self.peer("fe80::20", scope: "en1", local: "fe80::14de:6ae6:df1b:5aa2", on: "en1"),
            Self.peer("100.64.1.2", local: "100.101.102.103", on: "utun4"),
            Self.peer("fd7a:115c:a1e0::2", local: "fd7a:115c:a1e0::1", on: "utun4"),
            Self.peer("169.254.10.3", local: "169.254.10.2", on: "bridge0"),
            Self.peer("127.0.0.1", local: "127.0.0.1", on: "lo0"),
            Self.peer("::1", local: "::1", on: "lo0"),
        ] {
            #expect(Self.filter.admits(admitted), "\(admitted)")
        }
    }

    // A /24 under 192.168/16 at .1 that is one of the Mac's services is the person's network, not vmnet's.
    @Test func thePersonsOwnNetworkInVmnetsRangeStaysOpen() {
        let home = DevicePeerFilter.make(
            machineRanges: [], hostRanges: [Self.range("en0", "192.168.1.1/24")], services: ["en0"])
        #expect(home.interfaces.isEmpty)
        #expect(home.admits(Self.peer("192.168.1.20", local: "192.168.1.1", on: "en0")))
    }
}
