import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesEgress

@Suite(.timeLimit(.minutes(1))) struct LinkGuardTests {
    static func rig(_ mode: EgressMode, _ rules: String...) -> FilterRig {
        let rig = FilterRig(policy: EgressPolicy(mode: mode, rules: rules.map { try! EgressRule($0) }))
        rig.lease()
        return rig
    }

    @Test(arguments: EgressMode.allCases) func framesFromAnotherSourceMACOrAddressAreDroppedInEveryMode(
        mode: EgressMode
    ) {
        let rig = Self.rig(mode, "0.0.0.0/0")
        let anotherMAC = TestFrames.tcp(
            to: EgressFilterTests.remote4, TestFrames.TCP(), sourceMAC: MAC(value: 0x0200_0000_0077))
        let anotherAddress = TestFrames.tcp(
            from: TestFrames.address("192.168.65.3"), to: EgressFilterTests.remote4, TestFrames.TCP())
        #expect(rig.send([anotherMAC, anotherAddress]).isEmpty)
    }

    @Test(arguments: [EgressMode.allowlist, .blocked]) func unicastToANeighborsMACIsDroppedInAllowlistAndBlocked(
        mode: EgressMode
    ) {
        let rig = Self.rig(mode, "0.0.0.0/0")
        let toNeighbor = TestFrames.tcp(
            to: EgressFilterTests.remote4, TestFrames.TCP(), destinationMAC: TestFrames.peerMAC)
        #expect(rig.send(toNeighbor).isEmpty)
    }

    // An open run's IPv6 leaves from the address the network's prefix gives it by router advertisement, as an
    // allowlist's does, and from no other prefix; its egress, spoofing and loopback checks are IPv4's.
    @Test(arguments: EgressMode.allCases) func ipv6LeavesOnlyFromTheNetworksPrefix(mode: EgressMode) {
        let rig = Self.rig(mode, "[::/0]")
        let fromPrefix = TestFrames.tcp(from: TestFrames.guest6, to: EgressFilterTests.remote6, TestFrames.TCP())
        let otherPrefix = TestFrames.tcp(
            from: TestFrames.address("fd00:0:0:2::5"), to: EgressFilterTests.remote6, TestFrames.TCP())
        let toLoopback = TestFrames.tcp(from: TestFrames.guest6, to: TestFrames.address("::1"), TestFrames.TCP())

        #expect(rig.send(fromPrefix).count == (mode == .blocked ? 0 : 1))
        #expect(rig.send([otherPrefix, toLoopback]).isEmpty)
    }

    @Test func anOpenRunPassesUnicastToNeighbors() {
        let rig = Self.rig(.open)
        let toNeighbor = TestFrames.tcp(to: TestFrames.peer4, TestFrames.TCP(), destinationMAC: TestFrames.peerMAC)
        #expect(rig.send(toNeighbor).count == 1)
    }

    @Test func unicastToARuleAllowedPeerGoesToTheMACItAnswered() {
        let rig = Self.rig(.allowlist, "192.168.65.9/32")
        let reply = TestFrames.arp(
            operation: 2, senderMAC: TestFrames.peerMAC, sender: 0xC0A8_4109, target: 0xC0A8_4102,
            sourceMAC: TestFrames.peerMAC, destinationMAC: TestFrames.guestMAC, targetMAC: TestFrames.guestMAC)
        #expect(rig.fromNetwork([reply]).count == 1)
        let toPeer = TestFrames.tcp(to: TestFrames.peer4, TestFrames.TCP(), destinationMAC: TestFrames.peerMAC)
        #expect(rig.send(toPeer).count == 1)
        let toPeerByAnotherMAC = TestFrames.tcp(
            to: TestFrames.peer4, TestFrames.TCP(sourcePort: 40001), destinationMAC: MAC(value: 0x0200_0000_0042))
        #expect(rig.send(toPeerByAnotherMAC).isEmpty)
    }

    @Test func broadcastAndMulticastCarryOnlyARPDHCPNDAndMLD() {
        let rig = Self.rig(.allowlist, "0.0.0.0/0")
        let broadcastUDP = TestFrames.udp(
            to: .v4(0xFFFF_FFFF), destinationPort: 9, payload: [0], destinationMAC: .broadcast)
        #expect(rig.send(broadcastUDP).isEmpty)
        #expect(rig.send(TestFrames.arp(sender: 0xC0A8_4102, target: 0xC0A8_4101)).count == 1)
    }

    @Test func arpWithAnotherSenderIsDropped() {
        let rig = Self.rig(.allowlist, "0.0.0.0/0")
        #expect(rig.send(TestFrames.arp(sender: 0xC0A8_4101, target: 0xC0A8_4109)).isEmpty)
        #expect(
            rig.send(TestFrames.arp(senderMAC: TestFrames.peerMAC, sender: 0xC0A8_4102, target: 0xC0A8_4101)).isEmpty)
    }

    @Test func neighborMessagesWithAnotherTargetOrLinkLayerOptionAreDropped() {
        let rig = Self.rig(.allowlist, "0.0.0.0/0")
        let own = TestFrames.icmpv6(
            type: 136, from: TestFrames.linkLocal6, to: TestFrames.address("ff02::1"),
            body: [0x20, 0, 0, 0] + TestFrames.bytes(TestFrames.linkLocal6) + [2, 1]
                + TestFrames.macBytes(TestFrames.guestMAC),
            destinationMAC: MAC(value: 0x3333_0000_0001))
        #expect(rig.send(own).count == 1)
        let lying = TestFrames.icmpv6(
            type: 136, to: TestFrames.address("ff02::1"),
            body: [0x20, 0, 0, 0] + TestFrames.bytes(TestFrames.gateway6) + [2, 1]
                + TestFrames.macBytes(TestFrames.guestMAC),
            destinationMAC: MAC(value: 0x3333_0000_0001))
        let wrongOption = TestFrames.icmpv6(
            type: 135, to: TestFrames.address("ff02::1:ff00:1"),
            body: [0, 0, 0, 0] + TestFrames.bytes(TestFrames.gateway6) + [1, 1]
                + TestFrames.macBytes(TestFrames.peerMAC),
            destinationMAC: MAC(value: 0x3333_FF00_0001))
        #expect(rig.send([lying, wrongOption]).isEmpty)
    }

    @Test func guestRouterAdvertisementsRedirectsAndDHCPServerRepliesAreDropped() {
        let rig = Self.rig(.allowlist, "0.0.0.0/0")
        let advertisement = TestFrames.icmpv6(
            type: 134, to: TestFrames.address("ff02::1"), body: [64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
            destinationMAC: MAC(value: 0x3333_0000_0001))
        let serverReply = TestFrames.udp(
            to: .v4(0xFFFF_FFFF), sourcePort: 67, destinationPort: 68, payload: [UInt8](repeating: 0, count: 240),
            destinationMAC: .broadcast)
        #expect(rig.send([advertisement, serverReply]).isEmpty)
    }

    @Test func offLinkSourcesFromAnotherMACAreDropped() {
        let rig = Self.rig(.allowlist, "0.0.0.0/0")
        let forged = TestFrames.tcp(
            from: EgressFilterTests.remote4, to: TestFrames.guest4,
            TestFrames.TCP(sourcePort: 443, destinationPort: 40000),
            sourceMAC: TestFrames.peerMAC, destinationMAC: TestFrames.guestMAC)
        #expect(rig.fromNetwork([forged]).isEmpty)
    }

    @Test func theMacsMACIsPinnedFromTheMatchingACK() {
        let rig = FilterRig(policy: EgressPolicy(mode: .allowlist, rules: [try! EgressRule("0.0.0.0/0")]))
        // A neighbor's DHCP reply after the Mac's does not move the pin.
        rig.lease()
        _ = rig.fromNetwork([TestFrames.dhcp(type: 2, address: 0xC0A8_4102, sourceMAC: TestFrames.peerMAC)])
        let toMac = TestFrames.tcp(to: EgressFilterTests.remote4, TestFrames.TCP())
        let toNeighbor = TestFrames.tcp(
            to: EgressFilterTests.remote4, TestFrames.TCP(sourcePort: 40002), destinationMAC: TestFrames.peerMAC)
        #expect(rig.send(toMac).count == 1)
        #expect(rig.send(toNeighbor).isEmpty)
    }

    @Test func anotherNetworkClearsThePin() {
        let rig = FilterRig(policy: EgressPolicy(mode: .allowlist, rules: [try! EgressRule("0.0.0.0/0")]))
        rig.lease()
        let second = FakeLink()
        var network = TestFrames.network
        network.identity = TestClock()
        let made = rig.filter.port(network: network, upstream: second.link)
        made.activate()
        #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == nil)
        let request = TestFrames.dhcpRequest(from: .v4(0), to: .v4(0xFFFF_FFFF), destinationMAC: .broadcast)
        request.withUnsafeBytes { made.link.write([$0]) }
        second.queue(TestFrames.dhcp(type: 5, address: 0xC0A8_4102, sourceMAC: TestFrames.peerMAC))
        let buffers = [UnsafeMutableRawBufferPointer.allocate(byteCount: 2048, alignment: 1)]
        defer { for buffer in buffers { buffer.deallocate() } }
        _ = made.link.read(buffers)
        #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == TestFrames.peerMAC)
    }

    @Test func aReplacementOnTheSameNetworkKeepsTheValidatedIdentity() {
        let rig = Self.rig(.allowlist, "0.0.0.0/0")
        let made = rig.filter.port(network: TestFrames.network, upstream: rig.link.link)
        made.activate()
        let traffic = TestFrames.tcp(to: EgressFilterTests.remote4, TestFrames.TCP())
        traffic.withUnsafeBytes { made.link.write([$0]) }
        #expect(rig.link.frames == [traffic], "ordinary traffic can precede renewal")
        let renewal = TestFrames.dhcpRequest(to: TestFrames.gateway4)
        renewal.withUnsafeBytes { made.link.write([$0]) }
        #expect(rig.link.frames.last == renewal)
        rig.link.queue(TestFrames.dhcp(type: 5, address: 0xC0A8_4102))
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 2048, alignment: 1)
        defer { buffer.deallocate() }
        #expect(made.link.read([buffer]).count == 1)
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == 0xC0A8_4102)
        let spoof = TestFrames.tcp(from: TestFrames.peer4, to: EgressFilterTests.remote4, TestFrames.TCP())
        rig.link.clear()
        spoof.withUnsafeBytes { made.link.write([$0]) }
        #expect(rig.link.frames.isEmpty)
    }

    @Test func anotherNetworkRequiresBootstrapBeforeLearningAnAddress() {
        let rig = Self.rig(.allowlist, "0.0.0.0/0")
        var network = TestFrames.network
        network.identity = TestClock()
        let made = rig.filter.port(network: network, upstream: rig.link.link)
        made.activate()
        let traffic = TestFrames.tcp(to: EgressFilterTests.remote4, TestFrames.TCP())
        traffic.withUnsafeBytes { made.link.write([$0]) }
        #expect(rig.link.frames.isEmpty)
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil)
        let renewal = TestFrames.dhcpRequest(to: TestFrames.gateway4)
        renewal.withUnsafeBytes { made.link.write([$0]) }
        #expect(rig.link.frames.isEmpty)
        let bootstrap = TestFrames.dhcpRequest(from: .v4(0), to: .v4(0xFFFF_FFFF), destinationMAC: .broadcast)
        bootstrap.withUnsafeBytes { made.link.write([$0]) }
        #expect(rig.link.frames == [bootstrap])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil, "a request grants no address")
    }

    @Test(arguments: ["unknown", "guest", "gateway", "subnet", "mode"])
    func anUnconfirmedNetworkNeverInheritsTheLease(change: String) {
        let rig = Self.rig(.open)
        var network = TestFrames.network
        switch change {
        case "unknown": network.identity = nil
        case "guest": network.guestMAC = MACAddress("02:00:00:00:00:07")!
        case "gateway": network.gateway = IPv4Address("192.168.65.10")
        case "subnet": network.subnet = IPv4Subnet("192.168.66.0/24")
        default: network.mode = .hostOnly
        }
        rig.filter.port(network: network, upstream: rig.link.link).activate()
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil)
    }

    @Test(arguments: [false, true]) func anEmptyGuardAllowsOnlyValidatedDHCPBeforeItsACK(broadcast: Bool) {
        let rig = FilterRig(policy: EgressPolicy(mode: .allowlist, rules: [try! EgressRule("0.0.0.0/0")]))
        let traffic = TestFrames.tcp(to: EgressFilterTests.remote4, TestFrames.TCP())
        #expect(rig.send(traffic).isEmpty)
        #expect(rig.send(TestFrames.arp(sender: 0xC0A8_4102, target: 0xC0A8_4101)).isEmpty)
        let renewal = TestFrames.dhcpRequest(
            from: .v4(0), to: broadcast ? .v4(0xFFFF_FFFF) : TestFrames.gateway4,
            destinationMAC: .broadcast)
        #expect(rig.send(renewal).count == 1)
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil)
        #expect(rig.send(traffic).isEmpty)
        #expect(
            rig.send(
                TestFrames.dhcpRequest(
                    to: TestFrames.gateway4, destinationMAC: MAC(value: 0x0100_5E00_0001))
            ).isEmpty)
        var foreign = renewal
        if let parsed = TestFrames.parsed(foreign), let ip = parsed.ip {
            foreign.replaceSubrange(
                (ip.payloadOffset + 28)..<(ip.payloadOffset + 34),
                with: TestFrames.macBytes(TestFrames.peerMAC))
        }
        #expect(rig.send(foreign).isEmpty, "another DHCP client cannot use the guest's port")
        #expect(
            rig.send(TestFrames.udp(to: TestFrames.gateway4, sourcePort: 68, destinationPort: 67, payload: [0])).isEmpty
        )
        rig.lease()
        #expect(rig.send(traffic).count == 1)
    }

    @Test(arguments: EgressMode.allCases, [false, true])
    func dhcpCannotSpoofAnotherClientsAddress(mode: EgressMode, learned: Bool) {
        let rig = FilterRig(policy: EgressPolicy(mode: mode, rules: [try! EgressRule("0.0.0.0/0")]))
        if learned { rig.lease() }
        for source in [UInt32(0), 0xC0A8_4102, 0xC0A8_4109] {
            for clientAddress in [UInt32(0), 0xC0A8_4102, 0xC0A8_4109] {
                let request = TestFrames.dhcpRequest(
                    from: .v4(source), to: TestFrames.gateway4, destinationMAC: .broadcast,
                    clientAddress: clientAddress)
                let allowed = source == clientAddress && (source == 0 || (learned && source == 0xC0A8_4102))
                #expect(rig.send(request) == (allowed ? [request] : []))
            }
        }
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == (learned ? 0xC0A8_4102 : nil))
    }

    @Test(arguments: EgressMode.allCases)
    func dhcpCannotReachAnUnvalidatedUnicastMAC(mode: EgressMode) {
        let rig = FilterRig(policy: EgressPolicy(mode: mode, rules: [try! EgressRule("0.0.0.0/0")]))
        for learned in [false, true] {
            if learned { rig.lease() }
            for destination in [TestFrames.peerMAC, TestFrames.macMAC, MAC.broadcast] {
                let discover = TestFrames.dhcpRequest(
                    from: .v4(0), to: .v4(0xFFFF_FFFF), destinationMAC: destination,
                    type: 1, options: [43, 4, 1, 2, 3, 4])
                let allowed = destination == .broadcast || (learned && destination == TestFrames.macMAC)
                for _ in 0..<3 {
                    #expect(rig.send(discover) == (allowed ? [discover] : []))
                }
            }
            #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == (learned ? TestFrames.macMAC : nil))
        }
    }

    @Test(arguments: EgressMode.allCases, [false, true])
    func dhcpCannotImpersonateARelay(mode: EgressMode, learned: Bool) {
        let rig = FilterRig(policy: EgressPolicy(mode: mode, rules: [try! EgressRule("0.0.0.0/0")]))
        if learned { rig.lease() }
        let source = learned ? TestFrames.guest4 : .v4(0)
        for destination in [TestFrames.gateway4, .v4(0xFFFF_FFFF)] {
            let client = TestFrames.dhcpRequest(from: source, to: destination, destinationMAC: .broadcast)
            #expect(rig.send(client) == [client])
            let attacks = [
                TestFrames.dhcpRequest(
                    from: source, to: destination, destinationMAC: .broadcast, type: 1, relayAddress: 0xC0A8_4109),
                TestFrames.dhcpRequest(
                    from: source, to: destination, destinationMAC: .broadcast, hops: 1),
                TestFrames.dhcpRequest(
                    from: source, to: destination, destinationMAC: .broadcast, options: [82, 3, 1, 1, 42]),
                TestFrames.dhcpRequest(
                    from: source, to: destination, destinationMAC: .broadcast, options: [82, 0]),
            ]
            for attack in attacks { #expect(rig.send(attack).isEmpty) }
        }
    }

    @Test func onlyAPendingTransactionCanGrantIdentity() {
        let rig = FilterRig(policy: .open)
        let ack = TestFrames.dhcp(type: 5, address: 0xC0A8_4102, transactionID: 42)
        _ = rig.fromNetwork([ack])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil)
        #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == nil)
        let request = TestFrames.dhcpRequest(
            from: .v4(0), to: TestFrames.gateway4, destinationMAC: .broadcast, transactionID: 42)
        #expect(rig.send(request).count == 1)
        _ = rig.fromNetwork([TestFrames.dhcp(type: 5, address: 0xC0A8_4102, transactionID: 43)])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil)
        #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == nil)
        _ = rig.fromNetwork([ack])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == 0xC0A8_4102)
        #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == TestFrames.macMAC)
        #expect(rig.send(TestFrames.dhcpRequest(to: TestFrames.gateway4, transactionID: 43)).count == 1)
        _ = rig.fromNetwork([TestFrames.dhcp(type: 5, address: 0xC0A8_4103, transactionID: 43)])
        _ = rig.fromNetwork([ack])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == 0xC0A8_4103, "a completed ACK cannot be replayed")
    }

    @Test(arguments: [0, 239, 240, 242])
    func dhcpMustFitInsideTheUDPPayload(payloadLength: Int) throws {
        let rig = FilterRig(policy: .blocked)
        var request = TestFrames.dhcpRequest(from: .v4(0), to: TestFrames.gateway4, destinationMAC: .broadcast)
        let requestIP = try #require(TestFrames.parsed(request)?.ip)
        request.replaceSubrange(
            (requestIP.transportOffset + 4)..<(requestIP.transportOffset + 6),
            with: [UInt8((payloadLength + 8) >> 8), UInt8((payloadLength + 8) & 255)])
        #expect(rig.send(request).isEmpty)
        _ = rig.fromNetwork([TestFrames.dhcp(type: 5, address: 0xC0A8_4102)])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil, "a malformed request starts no transaction")
        #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == nil)
        let bootstrap = TestFrames.dhcpRequest(from: .v4(0), to: TestFrames.gateway4, destinationMAC: .broadcast)
        #expect(rig.send(bootstrap).count == 1)
        var ack = TestFrames.dhcp(type: 5, address: 0xC0A8_4102)
        let ackIP = try #require(TestFrames.parsed(ack)?.ip)
        ack.replaceSubrange(
            (ackIP.transportOffset + 4)..<(ackIP.transportOffset + 6),
            with: [UInt8((payloadLength + 8) >> 8), UInt8((payloadLength + 8) & 255)])
        _ = rig.fromNetwork([ack])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil)
        #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == nil)
        _ = rig.fromNetwork([TestFrames.dhcp(type: 5, address: 0xC0A8_4102)])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == 0xC0A8_4102)
    }

    @Test func spoofedACKsCannotGrantAnAddress() {
        let rig = FilterRig(policy: EgressPolicy(mode: .allowlist, rules: [try! EgressRule("0.0.0.0/0")]))
        _ = rig.send(TestFrames.dhcpRequest(from: .v4(0), to: TestFrames.gateway4, destinationMAC: .broadcast))
        _ = rig.fromNetwork([TestFrames.dhcp(type: 5, address: 0xC0A8_4177, client: TestFrames.peerMAC)])
        #expect(rig.filter.state.withLock { $0.guardian?.macMAC } == nil)
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == nil)
        rig.lease()
        _ = rig.send(TestFrames.dhcpRequest(to: TestFrames.gateway4))
        _ = rig.fromNetwork([
            TestFrames.dhcp(type: 5, address: 0xC0A8_4177, sourceMAC: TestFrames.peerMAC),
            TestFrames.dhcp(type: 5, address: 0xC0A8_4177, from: TestFrames.peer4),
            TestFrames.dhcp(type: 5, address: 0xCB00_7109),
        ])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == 0xC0A8_4102)
    }

    // On a shared network a Windows guest's ACK comes broadcast to every machine: only the guest's own gives a lease.
    @Test func anotherClientsBroadcastACKLeavesTheLease() {
        let rig = Self.rig(.allowlist, "0.0.0.0/0")
        _ = rig.fromNetwork([
            TestFrames.dhcp(type: 5, address: 0xC0A8_4177, client: TestFrames.peerMAC)
        ])
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == 0xC0A8_4102)
        #expect(rig.send(TestFrames.tcp(to: EgressFilterTests.remote4, TestFrames.TCP())).count == 1)
    }

    // DHCP passes without a flow only on the link: to the server or the broadcast address, and back from the server.
    @Test func dhcpOffTheLinkIsAFlowLikeAnyOther() {
        let rig = Self.rig(.blocked)
        let offLink = TestFrames.address("203.0.113.9")
        #expect(rig.send(TestFrames.dhcpRequest(to: offLink)).isEmpty)
        #expect(rig.send(TestFrames.dhcpRequest(to: TestFrames.gateway4)).count == 1, "a renewal to the server")
        let reply = TestFrames.dhcp(type: 5, address: 0xC0A8_4155, from: offLink, to: TestFrames.guest4)
        let delivered = rig.fromNetwork([reply]).compactMap(TestFrames.parsed)
        #expect(!delivered.contains { $0.udp?.sourcePort == 67 }, "the filter's own refusals only")
        #expect(rig.filter.state.withLock { $0.guardian?.lease } == 0xC0A8_4102, "the lease stays")
        let allowlist = Self.rig(.allowlist, "example.com")
        #expect(allowlist.send(TestFrames.dhcpRequest(to: offLink)).isEmpty)
    }

    // Neighbor and router messages stay on the link: off-link destinations and other hop limits are flows.
    @Test func neighborDiscoveryOffTheLinkIsRefused() {
        let rig = Self.rig(.blocked)
        let body =
            [0, 0, 0, 0] + TestFrames.bytes(TestFrames.gateway6) + [1, 1] + TestFrames.macBytes(TestFrames.guestMAC)
        let toRouter = TestFrames.icmpv6(
            type: 135, to: TestFrames.gateway6, body: body, destinationMAC: TestFrames.macMAC)
        #expect(rig.send(toRouter).count == 1, "unicast to an on-link address")
        let offLink = TestFrames.icmpv6(
            type: 135, to: TestFrames.address("2001:db8::5"), body: body, destinationMAC: TestFrames.macMAC)
        let lowHopLimit = TestFrames.icmpv6(
            type: 135, to: TestFrames.gateway6, body: body, destinationMAC: TestFrames.macMAC, hopLimit: 64)
        #expect(rig.send([offLink, lowHopLimit]).isEmpty)
    }

    @Test func droppedFramesAreLoggedAsLinkAndRateLimited() async {
        let rig = Self.rig(.allowlist, "0.0.0.0/0")
        let toNeighbor = TestFrames.tcp(
            to: EgressFilterTests.remote4, TestFrames.TCP(), destinationMAC: TestFrames.peerMAC)
        for _ in 0..<20 { rig.send(toNeighbor) }
        rig.clock.advance(seconds: 1.5)
        var records: [EgressRecord] = []
        for await batch in rig.filter.records {
            records += batch
            if records.contains(where: { $0.reason == .link }) { break }
        }
        let link = records.filter { $0.reason == .link }
        #expect(link.count == 1)
        #expect(link.first?.count == 20)
    }
}
