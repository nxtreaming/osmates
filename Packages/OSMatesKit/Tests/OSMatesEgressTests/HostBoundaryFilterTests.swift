import Foundation
import Network
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesEgress

extension FilterRig {
    // Every record of the run: the filter stops, which puts out the refusals of a second not yet over.
    func stopAndCollect() async -> [EgressRecord] {
        filter.stop()
        var records: [EgressRecord] = []
        for await batch in filter.records { records += batch }
        return records
    }

    var refusedCount: Int { filter.status().refused }
}

extension TestFrames {
    static func tagged(_ frame: [UInt8]) -> [UInt8] {
        var bytes = frame
        bytes.insert(contentsOf: [0x81, 0x00, 0x00, 0x05], at: 12)
        return bytes
    }

    // The IP header and first 8 bytes of a datagram from `source` to `destination`, as an error quotes it.
    static func quote(
        from source: HostAddress, port sourcePort: UInt16 = 53, to destination: HostAddress,
        port destinationPort: UInt16 = 5000
    ) -> [UInt8] {
        let datagram = udp(
            from: source, to: destination, sourcePort: sourcePort, destinationPort: destinationPort, payload: [1, 2])
        return Array(datagram[14..<(14 + (source.isIPv6 ? 48 : 28))])
    }

    // A port unreachable the guest sends to the Mac, quoting `quote`.
    static func guestError(quoting quote: [UInt8], ipv6: Bool, fragment: UInt16 = 0) -> [UInt8] {
        packet(
            from: ipv6 ? guest6 : guest4, to: ipv6 ? gateway6 : gateway4,
            protocolNumber: ipv6 ? IPProtocol.icmpv6 : IPProtocol.icmp,
            transport: (ipv6 ? [1, 4] : [3, 3]) + [0, 0, 0, 0, 0, 0] + quote, sourceMAC: guestMAC,
            destinationMAC: macMAC, fragment: fragment)
    }

    // An ICMPv6 port unreachable behind a Fragment header (offset and M as given) and Destination Options.
    static func fragmentedError(quoting quote: [UInt8], offsetField: UInt16 = 0, moreHeaders: Bool = true) -> [UInt8] {
        var frame = ethernet(source: guestMAC, destination: macMAC, type: EtherType.ipv6)
        let options: [UInt8] = moreHeaders ? [IPProtocol.icmpv6, 0, 1, 4, 0, 0, 0, 0] : []
        let fragment: [UInt8] = [
            moreHeaders ? IPProtocol.destinationOptions : IPProtocol.icmpv6, 0, UInt8(offsetField >> 8),
            UInt8(offsetField & 0xFF), 0, 0, 0x12, 0x34,
        ]
        let icmp: [UInt8] = [1, 4, 0, 0, 0, 0, 0, 0] + quote
        let payload = fragment + options + icmp
        frame += [0x60, 0, 0, 0, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF), IPProtocol.fragment, 64]
        frame += bytes(guest6) + bytes(gateway6) + payload
        return frame
    }

    // UDP 50000 to 5000 behind a Fragment header and, with `options`, Destination Options.
    static func fragmentedUDP(
        from source: HostAddress = guest6, to destination: HostAddress, offsetField: UInt16 = 1, options: Bool = false,
        sourceMAC: MAC = guestMAC, destinationMAC: MAC = macMAC
    ) -> [UInt8] {
        let length = 8 + 2000
        let udp: [UInt8] = [0xC3, 0x50, 0x13, 0x88, UInt8(length >> 8), UInt8(length & 0xFF), 0, 0]
        let destinationOptions: [UInt8] = options ? [IPProtocol.udp, 0, 1, 4, 0, 0, 0, 0] : []
        let fragment: [UInt8] = [
            options ? IPProtocol.destinationOptions : IPProtocol.udp, 0, UInt8(offsetField >> 8),
            UInt8(offsetField & 0xFF), 0, 0, 0x12, 0x34,
        ]
        let headers = offsetField >> 3 == 0 ? destinationOptions + udp : []
        let payload = fragment + headers + [UInt8](repeating: 7, count: 64)
        var frame = ethernet(source: sourceMAC, destination: destinationMAC, type: EtherType.ipv6)
        frame += [0x60, 0, 0, 0, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF), IPProtocol.fragment, 64]
        frame += bytes(source) + bytes(destination) + payload
        return frame
    }
}

extension EgressFilterTests {
    static let never = [
        "127.0.0.1", "127.0.0.2", "0.0.0.0", "::1", "::", "::ffff:127.0.0.1", "10.254.254.254", "fd00::1",
    ].map(TestFrames.address)

    static let wide = policy(.allowlist, "[::/0]", "0.0.0.0/0", "tcp host:1-65535", "udp host:1-65535")

    static func source(for destination: HostAddress) -> HostAddress {
        destination.isIPv6 ? TestFrames.guest6 : TestFrames.guest4
    }

    static func loopbackFrames(to destination: HostAddress) -> [[UInt8]] {
        let source = source(for: destination)
        var frames = [
            tcpFrame(to: destination, port: 8080),
            TestFrames.udp(from: source, to: destination, destinationPort: 53, payload: [1]),
            TestFrames.echo(from: source, to: destination),
            TestFrames.tagged(TestFrames.udp(from: source, to: destination, destinationPort: 5000, payload: [1])),
            TestFrames.packet(
                from: source, to: destination, protocolNumber: 47, transport: [0, 0, 0x08, 0],
                sourceMAC: TestFrames.guestMAC, destinationMAC: TestFrames.macMAC),
        ]
        if destination.isIPv6 {
            var later = TestFrames.udp(from: source, to: destination, destinationPort: 5000, payload: [1, 2, 3, 4])
            later.insert(contentsOf: [IPProtocol.udp, 0, 0, 0x10, 0, 0, 0, 1], at: 54)
            later[20] = IPProtocol.fragment
            later[19] = later[19] &+ 8
            frames.append(later)
        }
        return frames
    }

    @Test(arguments: [EgressMode.open, .allowlist, .blocked]) func dropsLoopbackInEveryMode(mode: EgressMode) async {
        let rig = FilterRig(policy: mode == .allowlist ? Self.wide : EgressPolicy(mode: mode))
        rig.lease()
        for destination in Self.never {
            #expect(rig.send(Self.loopbackFrames(to: destination)).isEmpty, "\(destination) in \(mode)")
        }
        #expect(rig.fromNetwork().isEmpty, "no reset or unreachable answers a loopback refusal")
        let tagged = TestFrames.tagged(TestFrames.udp(to: Self.remote4, destinationPort: 5000, payload: [1]))
        #expect(rig.send(tagged).isEmpty == (mode != .open))
        let records = await rig.stopAndCollect().filter { $0.decision == .refused }
        for destination in Self.never {
            let reasons = Set(records.filter { $0.address == destination.description }.map(\.reason))
            #expect(reasons == [.loopback], "\(destination): \(reasons)")
        }
        if mode != .open {
            #expect(records.contains { $0.address == Self.remote4.description && $0.reason == .link })
        }
    }

    @Test func hostIsEveryMacAddressButLoopback() async {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp host:5432"))
        rig.lease()
        for address in [TestFrames.gateway4, TestFrames.macLAN, TestFrames.macUtun] {
            #expect(rig.send(Self.tcpFrame(to: address, port: 5432)).count == 1, "\(address)")
        }
        #expect(rig.send(Self.tcpFrame(to: TestFrames.macLAN, port: 5433)).isEmpty)
        #expect(rig.fromNetwork().contains { Self.isReset($0, to: TestFrames.guest4) }, "a fast reset")
        let records = await rig.stopAndCollect()
        #expect(records.contains { $0.address == "192.168.50.54" && $0.port == 5433 && $0.reason == .host })
    }

    @Test func rangesNeverReachTheMac() async {
        let rig = FilterRig(policy: Self.policy(.allowlist, "192.168.0.0/16"))
        rig.lease()
        #expect(rig.send(Self.tcpFrame(to: TestFrames.macLAN, port: 5432)).isEmpty)
        #expect(rig.send(Self.tcpFrame(to: TestFrames.gateway4, port: 5432)).isEmpty)
        #expect(rig.send(Self.tcpFrame(to: TestFrames.address("192.168.50.99"), port: 5432)).count == 1)
        let records = await rig.stopAndCollect()
        #expect(records.contains { $0.address == "192.168.50.54" && $0.reason == .host })
    }

    // A neighbor advertisement from a peer, which the guard learns when a range allows its address.
    static func advertise(_ rig: FilterRig, _ address: HostAddress, mac: MAC = TestFrames.peerMAC) {
        let advertisement = TestFrames.icmpv6(
            type: 136, from: address, to: TestFrames.linkLocal6,
            body: [0x60, 0, 0, 0] + TestFrames.bytes(address) + [2, 1] + TestFrames.macBytes(mac), sourceMAC: mac,
            destinationMAC: TestFrames.guestMAC)
        _ = rig.fromNetwork([advertisement])
    }

    static func linkLocalSYN(to address: HostAddress, port: UInt16, mac: MAC, sourcePort: UInt16 = 40000) -> [UInt8] {
        TestFrames.tcp(
            from: TestFrames.linkLocal6, to: address, TestFrames.TCP(sourcePort: sourcePort, destinationPort: port),
            destinationMAC: mac)
    }

    @Test func aPeerSharingAMacLinkLocalIsAPeer() async {
        let enLinkLocal = TestFrames.address("fe80::1234")
        let rig = FilterRig(policy: Self.policy(.allowlist, "[fe80::/10]"))
        rig.lease()
        Self.advertise(rig, enLinkLocal)
        #expect(rig.send(Self.linkLocalSYN(to: enLinkLocal, port: 22, mac: TestFrames.peerMAC)).count == 1)
        #expect(rig.send(Self.linkLocalSYN(to: enLinkLocal, port: 22, mac: TestFrames.macMAC)).isEmpty)
        let records = await rig.stopAndCollect()
        #expect(records.contains { $0.address == "fe80::1234" && $0.reason == .host })
        let hostRule = FilterRig(policy: Self.policy(.allowlist, "tcp host:22"))
        hostRule.lease()
        #expect(
            hostRule.send(Self.linkLocalSYN(to: TestFrames.bridgeLinkLocal, port: 22, mac: TestFrames.macMAC)).count
                == 1)
    }

    @Test func aNameAtTheMacIsDecidedByHostRules() async {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp db.example:5432"))
        rig.lease()
        Self.resolve(rig, "db.example", to: ["192.168.50.54"])
        #expect(rig.send(Self.tcpFrame(to: TestFrames.macLAN, port: 5432)).isEmpty, "a name rule never reaches the Mac")
        let records = await rig.stopAndCollect()
        #expect(records.contains { $0.reason == .rebinding && $0.answers == ["192.168.50.54"] })
        #expect(records.contains { $0.address == "192.168.50.54" && $0.reason == .host })
    }

    @Test func followsAKeptAnswerByItsPorts() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp db.example:5432", "tcp host:5432"))
        rig.lease()
        Self.resolve(rig, "db.example", to: ["192.168.50.54"])
        #expect(rig.send(Self.tcpFrame(to: TestFrames.macLAN, port: 5432)).count == 1)
        #expect(rig.send(Self.tcpFrame(to: TestFrames.macLAN, port: 5433)).isEmpty)
        #expect(
            rig.send(TestFrames.udp(to: TestFrames.macLAN, destinationPort: 5432, payload: [1])).isEmpty,
            "the host rule is TCP's")
    }

    @Test func followsTheMacsAddresses() {
        let open = FilterRig(policy: .open)
        open.lease()
        let alias = TestFrames.address("10.77.7.7")
        let datagram = TestFrames.udp(to: alias, destinationPort: 5000, payload: [1])
        #expect(open.send(datagram).count == 1)
        open.filter.updateHostAddresses(
            HostAddressRead(
                sequence: 2,
                interfaces: TestFrames.hostInterfaces + [TestFrames.interface("lo0", "10.77.7.7/32", loopback: true)]))
        #expect(open.send(datagram).isEmpty, "the alias is the Mac's loopback now")

        let rig = FilterRig(policy: Self.policy(.allowlist, "192.168.0.0/16"))
        rig.lease()
        let lan = TestFrames.address("192.168.50.60")
        #expect(rig.send(Self.tcpFrame(to: lan, port: 22)).count == 1)
        rig.link.clear()
        rig.filter.updateHostAddresses(
            HostAddressRead(
                sequence: 2, interfaces: TestFrames.hostInterfaces + [TestFrames.interface("en0", "192.168.50.60/24")]))
        #expect(rig.link.frames.contains { Self.isReset($0, to: lan) }, "reset toward the Mac")
        #expect(rig.fromNetwork().contains { Self.isReset($0, to: TestFrames.guest4) })
        #expect(rig.send(Self.tcpFrame(to: lan, port: 22, flags: [.ack], sequence: 1001)).isEmpty)
    }

    // The port's snapshot (1) arrives after the monitor's later read (2); the filter keeps read 2.
    @Test func aPortsSnapshotNeverUndoesALaterRead() {
        let alias = TestFrames.interface("lo0", "10.77.7.7/32", loopback: true)
        let open = FilterRig(
            policy: .open, monitorRead: HostAddressRead(sequence: 2, interfaces: TestFrames.hostInterfaces + [alias]))
        open.lease()
        let datagram = TestFrames.udp(to: TestFrames.address("10.77.7.7"), destinationPort: 5000, payload: [1])
        #expect(open.send(datagram).isEmpty, "the alias of the later read")
        open.filter.updateHostAddresses(HostAddressRead(sequence: 1, interfaces: TestFrames.hostInterfaces))
        #expect(open.send(datagram).isEmpty, "an older read comes too late")
        open.filter.updateHostAddresses(HostAddressRead(sequence: 3, interfaces: TestFrames.hostInterfaces))
        #expect(open.send(datagram).count == 1, "a newer one without the alias")

        let lan = TestFrames.address("192.168.50.60")
        let rig = FilterRig(
            policy: Self.policy(.allowlist, "192.168.0.0/16"),
            monitorRead: HostAddressRead(
                sequence: 2, interfaces: TestFrames.hostInterfaces + [TestFrames.interface("en0", "192.168.50.60/24")]))
        rig.lease()
        #expect(rig.send(Self.tcpFrame(to: lan, port: 22)).isEmpty, "the Mac's new address needs a host rule")
    }

    @Test func dropsErrorsThatQuoteLoopbackOrAnotherDestination() async {
        let rig = FilterRig(policy: .open)
        rig.lease()
        let loopback = TestFrames.address("127.0.0.1")
        let quotedLoopback = TestFrames.quote(from: loopback, port: 5000, to: loopback, port: 53)
        #expect(rig.send(TestFrames.guestError(quoting: quotedLoopback, ipv6: false)).isEmpty)
        let toTheGuest = TestFrames.quote(from: TestFrames.gateway4, to: TestFrames.guest4)
        #expect(rig.send(TestFrames.guestError(quoting: toTheGuest, ipv6: false)).count == 1)
        let alias = TestFrames.quote(from: TestFrames.address("fd00::1"), to: TestFrames.guest6)
        #expect(rig.send(TestFrames.guestError(quoting: alias, ipv6: true)).isEmpty)
        let elsewhere = TestFrames.quote(from: TestFrames.gateway4, to: TestFrames.address("192.168.65.77"))
        #expect(rig.send(TestFrames.guestError(quoting: elsewhere, ipv6: false)).isEmpty)
        let cut = Array(toTheGuest.prefix(12))
        #expect(rig.send(TestFrames.guestError(quoting: cut, ipv6: false)).isEmpty)
        let records = await rig.stopAndCollect().filter { $0.decision == .refused }
        #expect(Set(records.map(\.reason)) == [.spoofed, .loopback, .notInspectable])
    }

    @Test func dropsFragmentedErrors() async {
        let rig = FilterRig(policy: .open)
        rig.lease()
        let quote = TestFrames.quote(from: TestFrames.gateway6, to: TestFrames.guest6)
        #expect(rig.send(TestFrames.fragmentedError(quoting: quote)).isEmpty, "atomic")
        #expect(rig.send(TestFrames.fragmentedError(quoting: quote, offsetField: 1)).isEmpty, "a first fragment")
        #expect(rig.send(TestFrames.fragmentedError(quoting: quote, offsetField: 0x10)).count == 1, "later: keyless")
        let ipv4 = TestFrames.guestError(
            quoting: TestFrames.quote(from: TestFrames.gateway4, to: TestFrames.guest4), ipv6: false, fragment: 0x2000)
        #expect(rig.send(ipv4).isEmpty)
        let first = TestFrames.packet(
            from: TestFrames.guest4, to: Self.remote4, protocolNumber: IPProtocol.icmp,
            transport: [8, 0, 0, 0, 0, 7, 0, 1] + [UInt8](repeating: 0, count: 16), sourceMAC: TestFrames.guestMAC,
            destinationMAC: TestFrames.macMAC, fragment: 0x2000)
        let second = TestFrames.packet(
            from: TestFrames.guest4, to: Self.remote4, protocolNumber: IPProtocol.icmp,
            transport: [UInt8](repeating: 0, count: 16), sourceMAC: TestFrames.guestMAC,
            destinationMAC: TestFrames.macMAC, fragment: 3)
        #expect(rig.send([first, second]).count == 2, "an echo in two fragments")
        let records = await rig.stopAndCollect().filter { $0.decision == .refused }
        #expect(!records.isEmpty && records.allSatisfy { $0.reason == .notInspectable })
    }

    // A first fragment's UDP length passes its end (RFC 768): Open passes fragments, other modes refuse them.
    @Test func passesFragmentedDatagramsInOpen() {
        let open = FilterRig(policy: .open)
        open.lease()
        for options in [false, true] {
            let first = TestFrames.fragmentedUDP(to: Self.remote6, options: options)
            #expect(open.send(first).count == 1, "a first fragment, options \(options)")
            #expect(
                open.send(TestFrames.fragmentedUDP(to: Self.remote6, offsetField: 0x48, options: options)).count == 1)
            let reply = TestFrames.fragmentedUDP(
                from: Self.remote6, to: TestFrames.guest6, options: options, sourceMAC: TestFrames.macMAC,
                destinationMAC: TestFrames.guestMAC)
            #expect(open.fromNetwork([reply]).count == 1, "from the network, options \(options)")
            #expect(open.send(TestFrames.fragmentedUDP(to: Self.remote6, offsetField: 0, options: options)).isEmpty)
            let group = TestFrames.fragmentedUDP(to: TestFrames.address("ff02::1"), options: options)
            #expect(open.send(group).isEmpty, "UDP to a group behind the headers")
        }
        let first4 = TestFrames.packet(
            from: TestFrames.guest4, to: Self.remote4, protocolNumber: IPProtocol.udp,
            transport: [0xC3, 0x50, 0x13, 0x88, 0x07, 0xD8, 0, 0] + [UInt8](repeating: 7, count: 64),
            sourceMAC: TestFrames.guestMAC, destinationMAC: TestFrames.macMAC, fragment: 0x2000)
        #expect(open.send(first4).count == 1, "an IPv4 first fragment")
        let reply4 = TestFrames.packet(
            from: Self.remote4, to: TestFrames.guest4, protocolNumber: IPProtocol.udp,
            transport: [0x13, 0x88, 0xC3, 0x50, 0x07, 0xD8, 0, 0] + [UInt8](repeating: 7, count: 64),
            sourceMAC: TestFrames.macMAC, destinationMAC: TestFrames.guestMAC, fragment: 0x2000)
        #expect(open.fromNetwork([reply4]).count == 1)
        let whole4 = TestFrames.packet(
            from: TestFrames.guest4, to: Self.remote4, protocolNumber: IPProtocol.udp,
            transport: [0xC3, 0x50, 0x13, 0x88, 0x07, 0xD8, 0, 0] + [UInt8](repeating: 7, count: 64),
            sourceMAC: TestFrames.guestMAC, destinationMAC: TestFrames.macMAC)
        #expect(open.send(whole4).isEmpty, "a whole datagram is held to its length")

        let rig = FilterRig(policy: Self.policy(.allowlist, "[::/0]", "0.0.0.0/0"))
        rig.lease()
        let before = rig.refusedCount
        #expect(rig.send(TestFrames.fragmentedUDP(to: Self.remote6, options: true)).isEmpty)
        #expect(rig.send(first4).isEmpty)
        #expect(rig.refusedCount == before + 2, "not inspectable")
    }

    static func onNetwork(_ subnet: String, gateway: String, policy: EgressPolicy) -> FilterRig {
        let bridge = TestFrames.interface("bridge100", gateway + "/24")
        let network = EgressFilter.Network(
            guestMAC: TestFrames.fixture(MACAddress("02:00:00:00:00:05")), gateway: IPv4Address(gateway),
            subnet: IPv4Subnet(subnet), gatewayIPv6: IPv6Address("fd00:0:0:1::1"), ipv6Prefix: TestFrames.prefix6,
            hostRead: HostAddressRead(sequence: 1, interfaces: TestFrames.lo0 + [bridge] + TestFrames.others))
        return FilterRig(policy: policy, network: network)
    }

    @Test(arguments: [("192.168.64.0/24", "192.168.64.1"), ("10.77.3.0/24", "10.77.3.1")])
    func holdsGroupDestinationsByTheirIPAddress(subnet: String, gateway: String) async {
        let policy = Self.policy(.allowlist, "udp 0.0.0.0/0:5000", "udp [::/0]:5000", "udp host:5000")
        let rig = Self.onNetwork(subnet, gateway: gateway, policy: policy)
        let gatewayValue = TestFrames.fixture(IPv4Address(gateway)).value
        _ = rig.send(TestFrames.dhcpRequest(from: .v4(0), to: .v4(gatewayValue), destinationMAC: .broadcast))
        rig.link.queue(TestFrames.dhcp(type: 5, address: gatewayValue + 1, from: .v4(gatewayValue)))
        _ = rig.fromNetwork()
        let guest = HostAddress.v4(gatewayValue + 1)
        let base = gatewayValue & 0xFFFF_FF00
        var groups: [UInt32] = [base | 0xFF, base, 0xFFFF_FFFF, 0xE000_0001, 0xE000_00FB]
        if gateway.hasPrefix("10.") { groups += [0x0AFF_FFFF, 0x0A00_0000] }
        for group in groups {
            let datagram = TestFrames.udp(from: guest, to: .v4(group), destinationPort: 5000, payload: [1])
            #expect(rig.send(datagram).isEmpty, "\(HostAddress.v4(group))")
        }
        let echo = TestFrames.echo(from: TestFrames.guest6, to: TestFrames.address("ff02::1"))
        #expect(rig.send(echo).isEmpty)
        let before = rig.refusedCount
        let allNodes = TestFrames.udp(
            from: TestFrames.guest6, to: TestFrames.address("ff02::1"), destinationPort: 5000, payload: [1])
        #expect(rig.send(allNodes).isEmpty)
        #expect(rig.refusedCount == before, "no record")
        #expect(rig.send(TestFrames.dhcpDiscover()).count == 1)
        let solicitation = TestFrames.icmpv6(
            type: 135, to: TestFrames.gateway6,
            body: [0, 0, 0, 0] + TestFrames.bytes(TestFrames.gateway6) + [1, 1]
                + TestFrames.macBytes(TestFrames.guestMAC),
            destinationMAC: TestFrames.macMAC)
        #expect(rig.send(solicitation).count == 1)
        let records = await rig.stopAndCollect().filter { $0.decision == .refused }
        for group in groups {
            #expect(records.contains { $0.address == HostAddress.v4(group).description && $0.reason == .link })
        }
        #expect(!records.contains { $0.address == "ff02::1" && $0.transport == "udp" })
        #expect(records.contains { $0.address == "ff02::1" && $0.transport == "icmpv6" && $0.reason == .link })

        let open = Self.onNetwork(subnet, gateway: gateway, policy: .open)
        _ = open.send(TestFrames.dhcpRequest(from: .v4(0), to: .v4(gatewayValue), destinationMAC: .broadcast))
        open.link.queue(TestFrames.dhcp(type: 5, address: gatewayValue + 1, from: .v4(gatewayValue)))
        _ = open.fromNetwork()
        for group in groups {
            let datagram = TestFrames.udp(from: guest, to: .v4(group), destinationPort: 5000, payload: [1])
            #expect(open.send(datagram).count == 1, "open keeps IPv4 groups: \(HostAddress.v4(group))")
        }
    }

    @Test(arguments: [EgressMode.open, .allowlist, .blocked]) func dropsIPv6MulticastDatagramsInEveryMode(
        mode: EgressMode
    ) async {
        let policy =
            mode == .allowlist ? Self.policy(.allowlist, "[::/0]", "udp host:1-65535") : EgressPolicy(mode: mode)
        let rig = FilterRig(policy: policy)
        rig.lease()
        let before = rig.refusedCount
        for group in ["ff02::1", "ff02::fb", "ff02::1:2", "ff05::1:3"].map(TestFrames.address) {
            guard case .v6(let bits) = group else { continue }
            let groupMAC = MAC(value: 0x3333_0000_0000 | (bits.low & 0xFFFF_FFFF))
            for port: UInt16 in [546, 547, 1900, 3702, 5353, 5000] {
                for (source, mac) in [(TestFrames.guest6, groupMAC), (TestFrames.linkLocal6, TestFrames.macMAC)] {
                    let datagram = TestFrames.udp(
                        from: source, to: group, sourcePort: 546, destinationPort: port, payload: [1, 0, 0, 1],
                        destinationMAC: mac)
                    #expect(rig.send(datagram).isEmpty, "\(group):\(port)")
                    #expect(rig.send(TestFrames.tagged(datagram)).isEmpty)
                }
            }
        }
        #expect(rig.refusedCount == before, "no record of any reason")
        for group in ["ff01::1", "ff11::1"].map(TestFrames.address) {
            #expect(
                rig.send(TestFrames.udp(from: TestFrames.guest6, to: group, destinationPort: 5000, payload: [1]))
                    .isEmpty)
        }
        if mode == .open {
            #expect(rig.send(TestFrames.echo(from: TestFrames.guest6, to: TestFrames.address("ff02::1"))).count == 1)
        }
        #expect(rig.send(TestFrames.listenerReport()).count == 1)
        let records = await rig.stopAndCollect().filter { $0.decision == .refused }
        #expect(Set(records.map(\.address)) == ["ff01::1", "ff11::1"])
        #expect(records.allSatisfy { $0.reason == .loopback })
    }

    @Test func aLinkLocalFlowKeepsItsClassAcrossPolicyChanges() async {
        let rig = FilterRig(policy: Self.policy(.allowlist, "[fe80::/10]", "tcp host:22"))
        rig.lease()
        let syn = Self.linkLocalSYN(to: TestFrames.bridgeLinkLocal, port: 22, mac: TestFrames.macMAC)
        #expect(rig.send(syn).count == 1, "the host rule allows it")
        rig.link.clear()
        rig.filter.apply(Self.policy(.allowlist, "[fe80::/10]"))
        #expect(rig.link.frames.contains { Self.isReset($0, to: TestFrames.bridgeLinkLocal) })
        #expect(rig.fromNetwork().contains { Self.isReset($0, to: TestFrames.linkLocal6) })
        let records = await rig.stopAndCollect()
        #expect(records.contains { $0.address == "fe80::b" && $0.reason == .policyChanged })
    }

    @Test func aPeersTupleIsNotReusedTowardTheMac() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "[fe80::/10]"))
        rig.lease()
        Self.advertise(rig, TestFrames.bridgeLinkLocal)
        let toPeer = Self.linkLocalSYN(to: TestFrames.bridgeLinkLocal, port: 22, mac: TestFrames.peerMAC)
        let datagramToPeer = TestFrames.udp(
            from: TestFrames.linkLocal6, to: TestFrames.bridgeLinkLocal, destinationPort: 5000, payload: [1],
            destinationMAC: TestFrames.peerMAC)
        #expect(rig.send([toPeer, datagramToPeer]).count == 2, "the range allows the peer")
        let toMac = Self.linkLocalSYN(to: TestFrames.bridgeLinkLocal, port: 22, mac: TestFrames.macMAC)
        var datagramToMac = datagramToPeer
        datagramToMac.replaceSubrange(0..<6, with: TestFrames.macBytes(TestFrames.macMAC))
        #expect(rig.send([toMac, datagramToMac]).isEmpty, "the same tuples at the Mac's MAC")
        #expect(rig.send(datagramToPeer).count == 1, "the peer's flow goes on")

        let hostRule = FilterRig(policy: Self.policy(.allowlist, "tcp host:22"))
        hostRule.lease()
        #expect(hostRule.send(toMac).count == 1)
        #expect(hostRule.send(toPeer).isEmpty, "a frame to an unknown MAC is the link's")
    }

    @Test func theFirstFailingStageNamesTheRefusal() async {
        let rig = FilterRig(policy: Self.policy(.allowlist, "0.0.0.0/0", "[::/0]", "udp host:1-65535"))
        rig.lease()
        let loopback = TestFrames.address("127.0.0.1")
        let spoofed = TestFrames.udp(
            from: TestFrames.address("192.168.65.3"), to: loopback, destinationPort: 5000, payload: [1])
        let tagged = [
            TestFrames.tagged(TestFrames.udp(to: loopback, destinationPort: 5000, payload: [1])),
            TestFrames.tagged(TestFrames.udp(to: Self.remote4, destinationPort: 5000, payload: [1])),
            TestFrames.tagged(
                TestFrames.udp(
                    from: TestFrames.guest6, to: TestFrames.address("ff02::fb"), destinationPort: 5353,
                    payload: [1])),
            TestFrames.tagged(
                TestFrames.udp(to: TestFrames.address("224.0.0.251"), destinationPort: 5353, payload: [1])),
        ]
        let error = TestFrames.guestError(
            quoting: TestFrames.quote(from: loopback, port: 53, to: TestFrames.guest4), ipv6: false)
        #expect(rig.send([spoofed] + tagged + [error]).isEmpty)
        let records = await rig.stopAndCollect().filter { $0.decision == .refused }
        func reasons(_ address: String) -> Set<EgressReason?> {
            Set(records.filter { $0.address == address }.map(\.reason))
        }
        #expect(reasons("127.0.0.1") == [.spoofed, .loopback])
        #expect(reasons(Self.remote4.description) == [.link])
        #expect(reasons("ff02::fb").isEmpty)
        #expect(reasons("224.0.0.251") == [.link])
        #expect(reasons("192.168.65.1") == [.loopback], "the error quoting loopback")

        let open = FilterRig(policy: .open)
        open.lease()
        #expect(open.send([tagged[1], tagged[3]]).count == 2)
    }

    @Test func answersItsOwnEndpointsBeforeTheBoundary() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        let query = TestFrames.query("example.com")
        let toGateway = rig.send(TestFrames.udp(to: TestFrames.gateway4, destinationPort: 53, payload: query))
        #expect(toGateway.count == 1)
        let toLAN = rig.send(TestFrames.udp(to: TestFrames.macLAN, destinationPort: 53, payload: query))
        #expect(toLAN.compactMap(TestFrames.parsed).first?.ip?.destination == TestFrames.gateway4, "to the proxy")
        let tcp = rig.send(Self.tcpFrame(to: TestFrames.gateway4, port: 53)).compactMap(TestFrames.parsed)
        #expect(tcp.first?.tcp?.destinationPort == 47980, "diverted to the worker")
    }

    // An ICMPv6 error from the network finds the flow of its sender's class.
    @Test func anErrorFindsItsFlowByTheSendersClass() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp host:22", "[fe80::/10]"))
        rig.lease()
        Self.advertise(rig, TestFrames.bridgeLinkLocal)
        let toMac = Self.linkLocalSYN(to: TestFrames.bridgeLinkLocal, port: 22, mac: TestFrames.macMAC)
        let toPeer = TestFrames.udp(
            from: TestFrames.linkLocal6, to: TestFrames.bridgeLinkLocal, destinationPort: 5000, payload: [1],
            destinationMAC: TestFrames.peerMAC)
        #expect(rig.send([toMac, toPeer]).count == 2)
        func error(about frame: [UInt8], type: UInt8, from mac: MAC) -> [UInt8] {
            TestFrames.packet(
                from: TestFrames.bridgeLinkLocal, to: TestFrames.linkLocal6, protocolNumber: IPProtocol.icmpv6,
                transport: [type, 0, 0, 0, 0, 0, 0x05, 0x00] + Array(frame[14..<62]), sourceMAC: mac,
                destinationMAC: TestFrames.guestMAC)
        }
        #expect(rig.fromNetwork([error(about: toMac, type: 2, from: TestFrames.macMAC)]).count == 1)
        #expect(rig.fromNetwork([error(about: toMac, type: 2, from: TestFrames.peerMAC)]).isEmpty)
        #expect(rig.fromNetwork([error(about: toPeer, type: 1, from: TestFrames.peerMAC)]).count == 1)
        #expect(rig.fromNetwork([error(about: toPeer, type: 1, from: TestFrames.macMAC)]).isEmpty)
    }

    @Test func aDivertedReplyFindsTheGuestsFlow() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "[fe80::/10]"))
        rig.lease()
        Self.advertise(rig, TestFrames.bridgeLinkLocal)
        for mac in [TestFrames.peerMAC, TestFrames.macMAC] {
            let port: UInt16 = mac == TestFrames.peerMAC ? 41000 : 41001
            let syn = Self.linkLocalSYN(to: TestFrames.bridgeLinkLocal, port: 53, mac: mac, sourcePort: port)
            let sent = rig.send(syn).compactMap(TestFrames.parsed)
            #expect(sent.first?.tcp?.destinationPort == 47981, "diverted")
            let synAck = TestFrames.tcp(
                from: TestFrames.gateway6, to: TestFrames.linkLocal6,
                TestFrames.TCP(
                    sourcePort: 47981, destinationPort: port, sequence: 7000, acknowledgment: 1001,
                    flags: [.syn, .ack]),
                sourceMAC: TestFrames.macMAC, destinationMAC: TestFrames.guestMAC)
            #expect(rig.fromNetwork([synAck]).count == 1)
            let key = FlowKey(
                protocolNumber: IPProtocol.tcp, guest: TestFrames.linkLocal6, guestPort: port,
                remote: TestFrames.bridgeLinkLocal, remotePort: 53, remoteIsMac: mac == TestFrames.macMAC)
            let flow = rig.filter.state.withLock { $0.flows[key] }
            #expect(flow?.remoteNext == 7001, "the flow of the guest's class: \(mac)")
        }
    }

    @Test func holdsTheBridgeAliasesBroadcasts() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "udp 10.0.0.0/8:5000", "udp 192.168.0.0/16:5000"))
        rig.lease()
        let targets = ["10.77.3.255", "10.255.255.255"].map(TestFrames.address)
        func datagram(_ address: HostAddress) -> [UInt8] {
            TestFrames.udp(to: address, destinationPort: 5000, payload: [1])
        }
        for target in targets { #expect(rig.send(datagram(target)).count == 1) }
        let alias = TestFrames.interface("bridge100", "10.77.3.1/24")
        rig.filter.updateHostAddresses(HostAddressRead(sequence: 2, interfaces: TestFrames.hostInterfaces + [alias]))
        for target in targets { #expect(rig.send(datagram(target)).isEmpty, "\(target) is the bridge's broadcast") }
        rig.filter.updateHostAddresses(HostAddressRead(sequence: 3, interfaces: TestFrames.hostInterfaces))
        for target in targets { #expect(rig.send(datagram(target)).count == 1) }
        let enBroadcast = TestFrames.address("192.168.50.255")
        #expect(rig.send(datagram(enBroadcast)).count == 1, "XNU refuses to forward another interface's broadcast")
    }
}

extension FrameParserTests {
    @Test func readsQuotedAddresses() throws {
        let quote4 = TestFrames.quote(from: TestFrames.gateway4, to: TestFrames.guest4)
        let error4 = try #require(TestFrames.parsed(TestFrames.guestError(quoting: quote4, ipv6: false)))
        let frame4 = TestFrames.guestError(quoting: quote4, ipv6: false)
        let read4 = frame4.withUnsafeBytes { FrameParser.quotedAddresses($0, error4.ip!) }
        #expect(read4?.source == TestFrames.gateway4 && read4?.destination == TestFrames.guest4)
        let quote6 = TestFrames.quote(from: TestFrames.gateway6, to: TestFrames.guest6)
        let frame6 = TestFrames.guestError(quoting: quote6, ipv6: true)
        let error6 = try #require(TestFrames.parsed(frame6))
        let read6 = frame6.withUnsafeBytes { FrameParser.quotedAddresses($0, error6.ip!) }
        #expect(read6?.source == TestFrames.gateway6 && read6?.destination == TestFrames.guest6)
        for (quote, ipv6) in [(Array(quote4.prefix(19)), false), (Array(quote6.prefix(39)), true)] {
            let frame = TestFrames.guestError(quoting: quote, ipv6: ipv6)
            let parsed = try #require(TestFrames.parsed(frame))
            #expect(frame.withUnsafeBytes { FrameParser.quotedAddresses($0, parsed.ip!) } == nil, "cut short")
        }
    }

    @Test func walksPastAFirstFragment() throws {
        let quote = TestFrames.quote(from: TestFrames.gateway6, to: TestFrames.guest6)
        for offsetField: UInt16 in [0, 1] {
            let parsed = try #require(
                TestFrames.parsed(TestFrames.fragmentedError(quoting: quote, offsetField: offsetField)))
            #expect(parsed.icmp?.type == 1, "Fragment, Destination Options, ICMPv6")
            #expect(parsed.ip?.isFragment == true && parsed.ip?.isLaterFragment == false)
        }
        var routing = TestFrames.fragmentedError(quoting: quote)
        routing[54] = IPProtocol.routing
        #expect(TestFrames.parsed(routing)?.icmp?.type == 1, "a Routing header after the Fragment")
        var past = TestFrames.fragmentedError(quoting: quote)
        past[63] = 200
        #expect(TestFrames.parsed(past) == nil, "a chain past the frame")
        var twice = TestFrames.fragmentedError(quoting: quote)
        twice[62] = IPProtocol.fragment
        #expect(TestFrames.parsed(twice) == nil, "two Fragment headers")
        let later = try #require(TestFrames.parsed(TestFrames.fragmentedError(quoting: quote, offsetField: 0x10)))
        #expect(later.ip?.isLaterFragment == true)
        #expect(later.ip?.transport == .other(IPProtocol.destinationOptions))
        let udp = try #require(TestFrames.parsed(TestFrames.fragmentedUDP(to: TestFrames.gateway6, options: true)))
        #expect(udp.ip?.isFirstFragment == true && udp.ip?.payloadLength == 64, "the datagram goes on past the frame")
        #expect(udp.ip?.transport == .udp(UDPHeader(sourcePort: 50000, destinationPort: 5000)))
        let atomic = TestFrames.fragmentedUDP(to: TestFrames.gateway6, offsetField: 0, options: true)
        #expect(TestFrames.parsed(atomic) == nil, "an atomic fragment's datagram is whole")
    }
}

extension LinkGuardTests {
    @Test func holdsTheBroadcastsItIsGiven() {
        let rig = Self.rig(.allowlist, "udp 0.0.0.0/0:5000")
        let toAlias = TestFrames.udp(to: TestFrames.address("10.77.3.255"), destinationPort: 5000, payload: [1])
        #expect(rig.send(toAlias).count == 1)
        rig.filter.state.withLock { $0.guardian?.broadcasts = [0x0A4D_03FF] }
        #expect(rig.send(toAlias).isEmpty)
        #expect(rig.send(TestFrames.dhcpDiscover()).count == 1)
        rig.filter.state.withLock { $0.guardian?.broadcasts = [0x0A4D_0300] }
        #expect(rig.send(toAlias).count == 1, "a new set replaces the old")
        let open = Self.rig(.open)
        open.filter.state.withLock { $0.guardian?.broadcasts = [0x0A4D_03FF] }
        #expect(open.send(toAlias).count == 1)
    }
}

extension UpstreamConnector {
    static let admitting = UpstreamConnector(permits: { _ in true }, parameters: { .tcp })
}

extension HTTPRelayTests {
    @Test func theGuardedConnectorRefusesTheMac() async throws {
        let connector = UpstreamConnector.guarded
        for text in ["127.0.0.1", "::1", "0.0.0.0", "::", "::ffff:127.0.0.1", "fe80::1", "fe80::99"] {
            #expect(!connector.permits(TestFrames.address(text)), "\(text)")
        }
        #expect(connector.permits(TestFrames.address("93.184.215.14")))
        let server = try Loopback()
        let serverPort = try await server.start()
        let guest = try Loopback(starts: false)
        let guestPort = try await guest.start()
        let client = Loopback.connect(to: guestPort)
        defer {
            guest.stop()
            server.stop()
            client.cancel()
        }
        let accepted = try await Self.first(of: guest)
        let relay = HTTPRelay(
            connection: accepted,
            entry: DivertEntry(
                remote: .v4(0x7F00_0001), remotePort: serverPort, kind: .http, rule: "example.com", name: nil,
                remoteIsMac: false),
            guest: .v4(0x7F00_0001), guestPort: 40000,
            filter: EgressFilter(
                machine: VirtualMachineID(), resolver: FakeResolver(), routeMTU: FakeHostRouteMTU(), listens: false),
            connector: connector, ended: { _ in })
        relay.start(on: guest.queue)
        #expect(await Loopback.receive(client, count: 1).ended, "the guest is reset before any byte")
        #expect(server.accepted.isEmpty)
    }

    // The production parameters never take lo0: each address a plain connection reaches over lo0 alone is refused.
    // 127.0.0.1 is one on every Mac. The Mac's own address is one where only lo0 reaches it; where its interface does
    // too, as en0 on GitHub's virtual Macs, the connection goes out that interface to the Mac as `host`, which the
    // filter decides before any relay connects (ADR-0153 points 6 and 9).
    @Test func prohibitsTheLoopbackInterface() async throws {
        let listener = try NWListener(using: .tcp)
        let (ports, readied) = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue { readied.yield(port) }
        }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .global())
        defer { listener.cancel() }
        let port = try #require(try await withDeadline(.seconds(5)) { await ports.first { _ in true } })
        var overLoopback: [String] = []
        for target in ["127.0.0.1", "::1"] + [Self.ownAddress()].compactMap(\.self) {
            let plain = try await Self.reach(target, port: port, using: .tcp)
            guard plain.isReady, plain.isOverLoopbackAlone else {
                print("\(target) is \(plain), so the guarded parameters are not tried on it")
                continue
            }
            overLoopback.append(target)
            let guarded = try await Self.reach(target, port: port, using: UpstreamConnector.guarded.parameters())
            #expect(!guarded.isReady, "\(target): \(guarded)")
        }
        #expect(overLoopback.contains("127.0.0.1"), "\(overLoopback)")
    }

    struct Reached: CustomStringConvertible {
        var isReady: Bool
        var interfaces: [(name: String, type: NWInterface.InterfaceType)]

        var isOverLoopbackAlone: Bool {
            !interfaces.isEmpty && interfaces.allSatisfy { $0.type == .loopback }
        }

        var description: String {
            let path = interfaces.map { "\($0.name) (\($0.type))" }.joined(separator: ", ")
            return "\(isReady ? "ready" : "refused") over \(path)"
        }
    }

    // Ready, or refused with `.waiting` or `.failed`, within 5 seconds, and the interfaces of its path then.
    static func reach(_ host: String, port: UInt16, using parameters: NWParameters) async throws -> Reached {
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: try #require(NWEndpoint.Port(rawValue: port)), using: parameters)
        defer { connection.cancel() }
        let (states, changed) = AsyncStream<Reached>.makeStream()
        connection.stateUpdateHandler = { state in
            let isReady: Bool
            switch state {
            case .ready: isReady = true
            case .waiting, .failed: isReady = false
            default: return
            }
            let interfaces = connection.currentPath?.availableInterfaces.map { (name: $0.name, type: $0.type) } ?? []
            changed.yield(Reached(isReady: isReady, interfaces: interfaces))
        }
        connection.start(queue: .global())
        let reached = try await withDeadline(.seconds(5)) { await states.first { _ in true } }
        return try #require(reached, "\(host) neither connected nor was refused")
    }

    // An IPv4 address of a broadcast interface that is up, from getifaddrs.
    static func ownAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap(\.self) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_BROADCAST != 0,
                let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            let value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            return IPv4Address(UInt32(bigEndian: value)).description
        }
        return nil
    }
}

extension LinkGuardTests {
    // The filter's bit tests say what HostBoundary's ranges say.
    @Test func theFiltersNeverTestIsTheDomains() {
        let samples = [
            "0.0.0.0", "0.255.255.255", "1.0.0.0", "126.255.255.255", "127.0.0.1", "127.255.255.255", "128.0.0.0",
            "255.255.255.255", "::", "::1", "::2", "::ffff:0.0.0.0", "::ffff:127.0.0.1", "::ffff:1.1.1.1", "::fffe:0:1",
            "::1:0:0:1", "ff01::1", "ff11::1", "ff02::1", "ff0e::1", "fe80::1", "fd00::1", "2001:db8::1",
        ]
        for text in samples {
            let address = TestFrames.fixture(IPAddress(text))
            #expect(HostAddress(address).isNever == HostBoundary.isNever(address), "\(text)")
        }
    }
}
