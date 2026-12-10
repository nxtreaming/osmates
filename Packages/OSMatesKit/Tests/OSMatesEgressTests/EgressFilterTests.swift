import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesEgress

@Suite(.timeLimit(.minutes(1)))
struct EgressFilterTests {
    static let remote4 = TestFrames.address("93.184.215.14")
    static let other4 = TestFrames.address("8.8.8.8")
    static let remote6 = TestFrames.address("2606:2800:21f:cb07::1")

    static func policy(_ mode: EgressMode, _ rules: String...) -> EgressPolicy {
        EgressPolicy(mode: mode, rules: rules.map { try! EgressRule($0) })
    }

    static func tcpFrame(
        to destination: HostAddress, port: UInt16, flags: TCPFlags = [.syn], sequence: UInt32 = 1000,
        payload: [UInt8] = [], from source: HostAddress? = nil
    ) -> [UInt8] {
        let source = source ?? (destination.isIPv6 ? TestFrames.guest6 : TestFrames.guest4)
        return TestFrames.tcp(
            from: source, to: destination,
            TestFrames.TCP(
                destinationPort: port, sequence: sequence, acknowledgment: flags.contains(.ack) ? 5000 : 0,
                flags: flags, payload: payload))
    }

    // The guest's answer from the proxy for `name`, through the forwarder, which binds it.
    static func resolve(_ rig: FilterRig, _ name: String, to addresses: [String], ipv6: Bool = false) {
        let query = TestFrames.query(name, type: ipv6 ? 28 : 1)
        rig.send(TestFrames.udp(to: TestFrames.gateway4, destinationPort: 53, payload: query))
        let records = addresses.map { ipv6 ? TestFrames.aaaa(name, $0) : TestFrames.a(name, $0) }
        let reply = TestFrames.udp(
            from: TestFrames.gateway4, to: TestFrames.guest4, sourcePort: 53, destinationPort: 50000,
            payload: TestFrames.answer(to: query, records: records), sourceMAC: TestFrames.macMAC,
            destinationMAC: TestFrames.guestMAC)
        _ = rig.fromNetwork([reply])
    }

    static func isReset(_ frame: [UInt8], to destination: HostAddress) -> Bool {
        guard let parsed = TestFrames.parsed(frame), let tcp = parsed.tcp else { return false }
        return tcp.flags.contains(.rst) && parsed.ip?.destination == destination
    }

    @Test(arguments: [false, true]) func startsBlocked(ipv6: Bool) {
        let rig = FilterRig(policy: nil)
        rig.lease()
        let destination = ipv6 ? Self.remote6 : Self.remote4
        #expect(rig.send(Self.tcpFrame(to: destination, port: 443)).isEmpty)
        let back = rig.fromNetwork()
        #expect(back.contains { Self.isReset($0, to: ipv6 ? TestFrames.guest6 : TestFrames.guest4) })
    }

    @Test(arguments: [false, true]) func opensAllowedFlowsAndResetsOthers(ipv6: Bool) {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp 93.184.215.14:443", "tcp [2606:2800:21f:cb07::1]:443"))
        rig.lease()
        let allowed = ipv6 ? Self.remote6 : Self.remote4
        let refused = ipv6 ? TestFrames.address("2001:4860:4860::8888") : Self.other4
        #expect(rig.send(Self.tcpFrame(to: allowed, port: 443)).count == 1)
        #expect(rig.send(Self.tcpFrame(to: refused, port: 443)).isEmpty)
        let reset = rig.fromNetwork().first { Self.isReset($0, to: ipv6 ? TestFrames.guest6 : TestFrames.guest4) }
        let parsed = reset.flatMap(TestFrames.parsed)
        // RFC 9293 3.10.7.1: SEQ 0, ACK the SYN's sequence plus one.
        #expect(parsed?.tcp?.acknowledgment == 1001)
        #expect(parsed?.tcp?.sequence == 0)
        #expect(parsed?.ip?.source == refused)
        #expect(reset.map { frame in frame.withUnsafeBytes { Checksum.isValid($0, parsed!.ip!) } } == true)
    }

    @Test(arguments: [false, true]) func refusesUDPAndICMPAsAdministrativelyProhibited(ipv6: Bool) throws {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp 93.184.215.14:443"))
        rig.lease()
        let destination = ipv6 ? Self.remote6 : Self.other4
        let source = ipv6 ? TestFrames.guest6 : TestFrames.guest4
        #expect(
            rig.send(TestFrames.udp(from: source, to: destination, destinationPort: 4500, payload: [1, 2])).isEmpty)
        #expect(rig.send(TestFrames.echo(from: source, to: destination)).isEmpty)
        let replies = rig.fromNetwork().compactMap(TestFrames.parsed)
        let unreachable = replies.compactMap(\.icmp)
        #expect(unreachable.count == 2)
        #expect(unreachable.allSatisfy { ipv6 ? ($0.type == 1 && $0.code == 1) : ($0.type == 3 && $0.code == 13) })
    }

    @Test(arguments: [false, true]) func holdsDataUntilTheServerNameIsAllowed(ipv6: Bool) {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        let address = ipv6 ? "2606:2800:21f:cb07::1" : "93.184.215.14"
        Self.resolve(rig, "example.com", to: [address], ipv6: ipv6)
        let destination = TestFrames.address(address)
        #expect(rig.send(Self.tcpFrame(to: destination, port: 443)).count == 1)
        let hello = TestFrames.clientHello(serverName: "example.com", recordSize: 60)
        let first = Self.tcpFrame(
            to: destination, port: 443, flags: [.ack, .psh], sequence: 1001, payload: Array(hello.prefix(50)))
        let second = Self.tcpFrame(
            to: destination, port: 443, flags: [.ack, .psh], sequence: 1051, payload: Array(hello.dropFirst(50)))
        #expect(rig.send(first).isEmpty)
        let released = rig.send(second)
        #expect(released.count == 2)
        #expect(released.compactMap(TestFrames.parsed).compactMap(\.tcp).map(\.sequence) == [1001, 1051])
    }

    @Test(arguments: [false, true]) func resetsBothWaysOnANameMismatch(ipv6: Bool) {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        let address = ipv6 ? "2606:2800:21f:cb07::1" : "93.184.215.14"
        Self.resolve(rig, "example.com", to: [address], ipv6: ipv6)
        let destination = TestFrames.address(address)
        rig.send(Self.tcpFrame(to: destination, port: 443))
        let hello = TestFrames.clientHello(serverName: "example.org")
        let sent = rig.send(
            Self.tcpFrame(to: destination, port: 443, flags: [.ack, .psh], sequence: 1001, payload: hello))
        #expect(sent.count == 1)
        #expect(sent.first.map { Self.isReset($0, to: destination) } == true)
        #expect(sent.compactMap(TestFrames.parsed).first?.tcp?.sequence == 1001, "where the server's data starts")
        #expect(rig.fromNetwork().contains { Self.isReset($0, to: ipv6 ? TestFrames.guest6 : TestFrames.guest4) })
    }

    @Test func refusesOtherBytesOn443() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        Self.resolve(rig, "example.com", to: ["93.184.215.14"])
        rig.send(Self.tcpFrame(to: Self.remote4, port: 443))
        let sent = rig.send(
            Self.tcpFrame(
                to: Self.remote4, port: 443, flags: [.ack, .psh], sequence: 1001,
                payload: Array("GET / HTTP/1.1\r\n".utf8)))
        #expect(sent.allSatisfy { Self.isReset($0, to: Self.remote4) })
    }

    @Test func decidesOtherPortsByAddress() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp example.com:22"))
        rig.lease()
        Self.resolve(rig, "example.com", to: ["93.184.215.14"])
        #expect(rig.send(Self.tcpFrame(to: Self.remote4, port: 22)).count == 1)
        #expect(rig.send(Self.tcpFrame(to: Self.remote4, port: 23)).isEmpty)
    }

    @Test func refusesAddressesItDidNotResolve() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        #expect(rig.send(Self.tcpFrame(to: Self.remote4, port: 443)).isEmpty)
    }

    @Test func resolvesAnUnseenServerNameBeforeDeciding() async throws {
        let rig = FilterRig(policy: Self.policy(.allowlist, "*.example.com"))
        rig.lease()
        Self.resolve(rig, "www.example.com", to: ["93.184.215.14"])
        rig.resolver.set(
            "api.example.com",
            .records([ResolvedRecord(name: "api.example.com", type: 1, ttl: 60, data: [93, 184, 215, 14])]))
        rig.send(Self.tcpFrame(to: Self.remote4, port: 443))
        let hello = TestFrames.clientHello(serverName: "api.example.com")
        let held = Self.tcpFrame(to: Self.remote4, port: 443, flags: [.ack, .psh], sequence: 1001, payload: hello)
        rig.link.clear()
        let pointer = UnsafeMutableRawBufferPointer.allocate(byteCount: held.count, alignment: 1)
        held.withUnsafeBytes { pointer.copyMemory(from: $0) }
        defer { pointer.deallocate() }
        rig.port.write([UnsafeRawBufferPointer(pointer)])
        try await eventually(timeout: .seconds(2)) { !rig.link.frames.isEmpty }
        #expect(rig.resolver.queries == ["api.example.com 1"])
        #expect(rig.link.frames.count == 1)
    }

    @Test func divertsPort80NameFlowsToTheRelay() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        Self.resolve(rig, "example.com", to: ["93.184.215.14"])
        let sent = rig.send(Self.tcpFrame(to: Self.remote4, port: 80))
        let parsed = sent.first.flatMap(TestFrames.parsed)
        #expect(parsed?.ip?.destination == TestFrames.gateway4)
        #expect(parsed?.tcp?.destinationPort == 47980)
        #expect(sent.first.map { frame in frame.withUnsafeBytes { Checksum.isValid($0, parsed!.ip!) } } == true)
        // The listener's answer goes back as from where the guest connected.
        let synAck = TestFrames.tcp(
            from: TestFrames.gateway4, to: TestFrames.guest4,
            TestFrames.TCP(
                sourcePort: 47980, destinationPort: 40000, sequence: 7000, acknowledgment: 1001, flags: [.syn, .ack]),
            sourceMAC: TestFrames.macMAC, destinationMAC: TestFrames.guestMAC)
        let back = rig.fromNetwork([synAck]).compactMap(TestFrames.parsed)
        #expect(back.first?.ip?.source == Self.remote4)
        #expect(back.first?.tcp?.sourcePort == 80)
    }

    @Test func divertsDNSOverTCP() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        let sent = rig.send(Self.tcpFrame(to: Self.other4, port: 53))
        let parsed = sent.first.flatMap(TestFrames.parsed)
        #expect(parsed?.ip?.destination == TestFrames.gateway4)
        #expect(parsed?.tcp?.destinationPort == 47980)
    }

    @Test func letsTheMacConnectInEveryMode() {
        let rig = FilterRig(policy: .blocked)
        rig.lease()
        let syn = TestFrames.tcp(
            from: TestFrames.gateway4, to: TestFrames.guest4,
            TestFrames.TCP(sourcePort: 50123, destinationPort: 22, sequence: 9000, flags: [.syn]),
            sourceMAC: TestFrames.macMAC, destinationMAC: TestFrames.guestMAC)
        #expect(rig.fromNetwork([syn]).count == 1)
        let synAck = TestFrames.tcp(
            from: TestFrames.guest4, to: TestFrames.gateway4,
            TestFrames.TCP(
                sourcePort: 22, destinationPort: 50123, sequence: 100, acknowledgment: 9001, flags: [.syn, .ack]))
        #expect(rig.send(synAck).count == 1)
    }

    @Test func refusesConnectionsFromPeerMachinesWhenRestricted() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        let syn = TestFrames.tcp(
            from: TestFrames.peer4, to: TestFrames.guest4,
            TestFrames.TCP(sourcePort: 50123, destinationPort: 22, flags: [.syn]), sourceMAC: TestFrames.peerMAC,
            destinationMAC: TestFrames.guestMAC)
        #expect(rig.fromNetwork([syn]).isEmpty)
    }

    @Test func passesDHCPARPAndNeighborDiscovery() {
        let rig = FilterRig(policy: .blocked)
        #expect(rig.send(TestFrames.dhcpDiscover()).count == 1)
        rig.lease()
        #expect(rig.send(TestFrames.arp(sender: 0xC0A8_4102, target: 0xC0A8_4101)).count == 1)
        let solicitation = TestFrames.icmpv6(
            type: 135, to: TestFrames.address("ff02::1:ff00:1"),
            body: [0, 0, 0, 0] + TestFrames.bytes(TestFrames.gateway6) + [1, 1]
                + TestFrames.macBytes(TestFrames.guestMAC),
            destinationMAC: MAC(value: 0x3333_FF00_0001))
        #expect(rig.send(solicitation).count == 1)
    }

    @Test(arguments: EgressMode.allCases) func dropsSpoofedSourcesInEveryMode(mode: EgressMode) {
        let rig = FilterRig(policy: EgressPolicy(mode: mode, rules: [try! EgressRule("0.0.0.0/0")]))
        rig.lease()
        let anotherMAC = TestFrames.tcp(
            to: Self.remote4, TestFrames.TCP(destinationPort: 443), sourceMAC: MAC(value: 0x0200_0000_0099))
        let anotherAddress = TestFrames.tcp(
            from: TestFrames.address("192.168.65.77"), to: Self.remote4, TestFrames.TCP())
        let outsidePrefix = TestFrames.tcp(
            from: TestFrames.address("fd99::5"), to: Self.remote6, TestFrames.TCP())
        let theMacsAddress = TestFrames.tcp(from: TestFrames.gateway4, to: Self.remote4, TestFrames.TCP())
        #expect(rig.send([anotherMAC, anotherAddress, outsidePrefix, theMacsAddress]).isEmpty)
    }

    @Test func dropsTagsOptionsFragmentsAndMulticastWhenRestricted() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "0.0.0.0/0"))
        rig.lease()
        var tagged = Self.tcpFrame(to: Self.remote4, port: 443)
        tagged.insert(contentsOf: [0x81, 0x00, 0x00, 0x05], at: 12)
        let options = TestFrames.tcp(to: Self.remote4, TestFrames.TCP(), ipOptions: [0x94, 0x04, 0, 0])
        let fragment = TestFrames.tcp(to: Self.remote4, TestFrames.TCP(), fragment: 0x2000)
        let multicast = TestFrames.udp(
            to: TestFrames.address("224.0.0.251"), destinationPort: 5353, payload: [0],
            destinationMAC: MAC(value: 0x0100_5E00_00FB))
        #expect(rig.send([tagged, options, fragment, multicast]).isEmpty)
        let open = FilterRig(policy: .open)
        open.lease()
        #expect(open.send([options, fragment, multicast]).count == 3)
    }

    @Test func blockedModeSendsNothingOut() {
        let rig = FilterRig(policy: .blocked)
        rig.lease()
        let frames = [
            Self.tcpFrame(to: Self.remote4, port: 443),
            TestFrames.udp(to: Self.other4, destinationPort: 123, payload: [0]),
            TestFrames.echo(to: Self.other4),
            TestFrames.udp(to: TestFrames.gateway4, destinationPort: 53, payload: TestFrames.query("example.com")),
        ]
        #expect(rig.send(frames).isEmpty)
    }

    @Test func endsFlowsANewPolicyRefuses() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp 93.184.215.14:443"))
        rig.lease()
        rig.send(Self.tcpFrame(to: Self.remote4, port: 443))
        let synAck = TestFrames.tcp(
            from: Self.remote4, to: TestFrames.guest4,
            TestFrames.TCP(
                sourcePort: 443, destinationPort: 40000, sequence: 7000, acknowledgment: 1001, flags: [.syn, .ack]),
            sourceMAC: TestFrames.macMAC, destinationMAC: TestFrames.guestMAC)
        _ = rig.fromNetwork([synAck])
        rig.link.clear()
        rig.filter.apply(.blocked)
        #expect(rig.link.frames.contains { Self.isReset($0, to: Self.remote4) })
        let toRemote = rig.link.frames.compactMap(TestFrames.parsed).first?.tcp
        #expect(toRemote?.sequence == 1001)
        #expect(rig.fromNetwork().contains { Self.isReset($0, to: TestFrames.guest4) })
        #expect(rig.send(Self.tcpFrame(to: Self.remote4, port: 443, flags: [.ack], sequence: 1001)).isEmpty)
    }

    @Test func keepsResolvedNamesAcrossChanges() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        Self.resolve(rig, "example.com", to: ["93.184.215.14"])
        rig.filter.apply(Self.policy(.allowlist, "tcp example.com:22"))
        #expect(rig.send(Self.tcpFrame(to: Self.remote4, port: 22)).count == 1)
    }

    @Test func passesCoalescedFramesWhole() {
        let rig = FilterRig(policy: .open)
        rig.lease()
        rig.send(Self.tcpFrame(to: Self.remote4, port: 443))
        let large = Self.tcpFrame(
            to: Self.remote4, port: 443, flags: [.ack], sequence: 1001,
            payload: [UInt8](repeating: 0xAB, count: 58 * 1024))
        let sent = rig.send(large)
        #expect(sent.count == 1)
        #expect(sent.first?.count == large.count)
    }

    @Test func callsReadableWhileInjectedFramesWait() async throws {
        let rig = FilterRig(policy: .blocked)
        rig.lease()
        let called = Locked(false)
        rig.port.onReadable { called.set(true) }
        rig.send(Self.tcpFrame(to: Self.remote4, port: 443))
        try await eventually(timeout: .seconds(2)) { called.value }
        #expect(called.value)
    }

    @Test func rebindKeepsTheFilterAndStopsTheOldUpstream() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp 93.184.215.14:443"))
        rig.lease()
        let second = FakeLink()
        let made = rig.filter.port(network: TestFrames.network, upstream: second.link)
        made.activate()
        let port = made.link
        rig.port.stop()
        #expect(rig.link.stopped)
        second.queue(TestFrames.dhcp(type: 5, address: 0xC0A8_4102))
        let buffers = [UnsafeMutableRawBufferPointer.allocate(byteCount: 2048, alignment: 1)]
        defer { for buffer in buffers { buffer.deallocate() } }
        _ = port.read(buffers)
        let frame = Self.tcpFrame(to: Self.remote4, port: 443)
        frame.withUnsafeBytes { port.write([$0]) }
        #expect(second.frames.count == 1)
    }

    @Test func recordsEachDecisionOnceAndCoalescesRepeats() async {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp 93.184.215.14:443"))
        rig.lease()
        for _ in 0..<5 { rig.send(Self.tcpFrame(to: Self.other4, port: 443)) }
        rig.send(Self.tcpFrame(to: Self.remote4, port: 443))
        rig.clock.advance(seconds: 1.5)
        var records: [EgressRecord] = []
        for await batch in rig.filter.records {
            records += batch
            if records.contains(where: { $0.decision == .refused }) { break }
        }
        let refused = records.filter { $0.decision == .refused }
        #expect(refused.count == 1)
        #expect(refused.first?.count == 5)
        #expect(refused.first?.reason == .noRule)
        #expect(records.filter { $0.decision == .allowed && $0.type == .connection }.count == 1)
    }

    // A program's end takes the refusals held for their second at once, and they don't come again (ADR-0242 point 2).
    @Test func takesTheRefusalsItHoldsBeforeTheirSecondEnds() async {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp 93.184.215.14:443"))
        rig.lease()
        for _ in 0..<3 { rig.send(Self.tcpFrame(to: Self.other4, port: 443)) }
        let taken = rig.filter.takePending().filter { $0.decision == .refused }
        #expect(taken.count == 1 && taken.first?.count == 3 && taken.first?.reason == .noRule)
        #expect(rig.filter.takePending().isEmpty)
        rig.clock.advance(seconds: 1.5)
        rig.filter.stop()
        var records: [EgressRecord] = []
        for await batch in rig.filter.records {
            records += batch
        }
        #expect(!records.contains { $0.decision == .refused })
    }

    // The run's end: the flows end, the refusals of a second not over yet go out, then the records finish and nothing
    // passes.
    @Test func stopFinishesItsRecordsWithTheLastOnes() async {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp 93.184.215.14:443"))
        rig.lease()
        rig.send(Self.tcpFrame(to: Self.remote4, port: 443))
        for _ in 0..<3 { rig.send(Self.tcpFrame(to: Self.other4, port: 443)) }
        rig.filter.stop()
        rig.filter.stop()
        var records: [EgressRecord] = []
        for await batch in rig.filter.records {
            records += batch
        }
        #expect(records.contains { $0.type == .end && $0.address == "93.184.215.14" })
        let refused = records.filter { $0.decision == .refused }
        #expect(refused.count == 1 && refused.first?.count == 3)
        #expect(rig.send(Self.tcpFrame(to: Self.remote4, port: 443)).isEmpty)
    }

    @Test func keepsTheFlowLimit() {
        let rig = FilterRig(policy: .open)
        rig.lease()
        let frames = (0..<(FlowTable.limit + 1)).map { index in
            TestFrames.tcp(
                to: Self.remote4,
                TestFrames.TCP(
                    sourcePort: UInt16(1024 + index % 60000), destinationPort: UInt16(1 + index / 60000), flags: [.syn])
            )
        }
        let sent = rig.send(frames)
        #expect(sent.count == FlowTable.limit)
    }

    @Test func aDivertWaitsForItsListener() {
        let filter = EgressFilter(
            machine: VirtualMachineID(), resolver: FakeResolver(), routeMTU: FakeHostRouteMTU(), listens: false)
        filter.apply(Self.policy(.allowlist, "example.com"))
        let link = FakeLink()
        let made = filter.port(network: TestFrames.network, upstream: link.link)
        made.activate()
        let frame = Self.tcpFrame(to: Self.other4, port: 53)
        frame.withUnsafeBytes { made.link.write([$0]) }
        #expect(link.frames.isEmpty)
    }

    // A port takes over the filter only once activated, as when its attachment goes on the device: one made and
    // never used leaves the current port as it was (ADR-0086 decision 2).
    @Test func aPortPassesNothingUntilActivated() {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp 93.184.215.14:443"))
        rig.lease()
        let second = FakeLink()
        let made = rig.filter.port(network: TestFrames.network, upstream: second.link)
        let frame = Self.tcpFrame(to: Self.remote4, port: 443)
        frame.withUnsafeBytes { made.link.write([$0]) }
        #expect(second.frames.isEmpty, "a port not activated passes nothing")
        #expect(rig.send(Self.tcpFrame(to: Self.remote4, port: 443, sequence: 2000)).count == 1, "the current one")
        made.activate()
        #expect(rig.send(Self.tcpFrame(to: Self.remote4, port: 443, sequence: 3000)).isEmpty, "the old one is stale")
    }

    // MLD carries a hop-by-hop Router Alert, which a restricted run passes on the link without a refusal.
    @Test(arguments: [EgressMode.allowlist, .blocked]) func passesListenerReportsOnTheLink(mode: EgressMode) {
        let rig = FilterRig(policy: EgressPolicy(mode: mode))
        rig.lease()
        #expect(rig.send(TestFrames.listenerReport()).count == 1)
        #expect(rig.send(TestFrames.listenerReport(hopLimit: 64)).isEmpty, "only hop limit 1 is MLD's")
        #expect(rig.filter.status().refused == 1)
    }

    // Path MTU discovery: an error about an allowed flow reaches the guest, one about anything else does not.
    @Test(arguments: [false, true]) func passesICMPErrorsAboutAllowedFlows(ipv6: Bool) {
        let rig = FilterRig(policy: Self.policy(.allowlist, "tcp 93.184.215.14:443", "tcp [2606:2800:21f:cb07::1]:443"))
        rig.lease()
        let syn = Self.tcpFrame(to: ipv6 ? Self.remote6 : Self.remote4, port: 443)
        #expect(rig.send(syn).count == 1)
        let router = TestFrames.address(ipv6 ? "2001:db8::1" : "203.0.113.1")
        let tooBig = TestFrames.error(about: syn, from: router, type: ipv6 ? 2 : 3, code: ipv6 ? 0 : 4)
        #expect(rig.fromNetwork([tooBig]).count == 1)
        let other = Self.tcpFrame(to: ipv6 ? TestFrames.address("2001:db8::99") : Self.other4, port: 443)
        let unrelated = TestFrames.error(about: other, from: router, type: ipv6 ? 2 : 3, code: ipv6 ? 0 : 4)
        #expect(rig.fromNetwork([unrelated]).isEmpty)
    }

    // The worker's own lookups strip what is not globally reachable, as the forwarder does: a held hello's name bound
    // to a public and a loopback address lets the loopback one in no flow (ADR-0086 decision 12).
    @Test func stripsPrivateAnswersOfItsOwnLookups() async throws {
        let rig = FilterRig(policy: Self.policy(.allowlist, "*.example.com"))
        rig.lease()
        Self.resolve(rig, "www.example.com", to: ["93.184.215.14"])
        rig.resolver.set(
            "evil.example.com",
            .records([
                ResolvedRecord(name: "evil.example.com", type: 1, ttl: 60, data: [93, 184, 215, 14]),
                ResolvedRecord(name: "evil.example.com", type: 1, ttl: 60, data: [127, 0, 0, 1]),
            ]))
        rig.send(Self.tcpFrame(to: Self.remote4, port: 443))
        let hello = TestFrames.clientHello(serverName: "evil.example.com")
        rig.send(Self.tcpFrame(to: Self.remote4, port: 443, flags: [.ack, .psh], sequence: 1001, payload: hello))
        try await eventually(timeout: .seconds(2)) { !rig.link.frames.isEmpty }
        #expect(rig.send(Self.tcpFrame(to: TestFrames.address("127.0.0.1"), port: 443, sequence: 5000)).isEmpty)
    }

    // A port-80 request on an address no rule allows privately is refused before any lookup; an answer's loopback
    // address does not bind.
    @Test func refusesRequestsToPrivateAddresses() async {
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"))
        rig.lease()
        rig.resolver.set(
            "example.com",
            .records([
                ResolvedRecord(name: "example.com", type: 1, ttl: 60, data: [93, 184, 215, 14]),
                ResolvedRecord(name: "example.com", type: 1, ttl: 60, data: [127, 0, 0, 1]),
            ]))
        func check(_ remote: String) async -> Bool {
            let entry = DivertEntry(
                remote: TestFrames.address(remote), remotePort: 80, kind: .http, rule: "example.com", name: nil,
                remoteIsMac: false)
            return await withCheckedContinuation { done in
                rig.filter.checkRequest(origin: "example.com", entry: entry, guest: TestFrames.guest4, port: 40000) {
                    done.resume(returning: $0)
                }
            }
        }
        #expect(await check("93.184.215.14"))
        #expect(await !check("127.0.0.1"))
        #expect(await !check("10.0.0.5"))
    }

    // On a host-only network nothing reaches past the Mac: port 80 is not relayed, DNS over TCP not diverted, and
    // the Mac's resolver answers no query.
    @Test func usesNeitherTheRelayNorTheResolverOnAHostOnlyNetwork() {
        var network = TestFrames.network
        network.mode = .hostOnly
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com"), network: network)
        rig.lease()
        Self.resolve(rig, "example.com", to: ["93.184.215.14"])
        let http = rig.send(Self.tcpFrame(to: Self.remote4, port: 80)).compactMap(TestFrames.parsed)
        #expect(http.first?.ip?.destination == Self.remote4 && http.first?.tcp?.destinationPort == 80, "not relayed")
        #expect(rig.send(Self.tcpFrame(to: Self.other4, port: 53)).isEmpty, "not diverted, and no rule allows it")
        let open = FilterRig(policy: .open, network: network)
        open.lease()
        let dns = open.send(Self.tcpFrame(to: TestFrames.gateway4, port: 53)).compactMap(TestFrames.parsed)
        #expect(dns.first?.tcp?.destinationPort == 53, "not diverted")
        let query = TestFrames.udp(
            from: TestFrames.guest6, to: TestFrames.gateway6, destinationPort: 53,
            payload: TestFrames.query("x.example"))
        #expect(open.send(query).isEmpty)
        #expect(open.resolver.queries.isEmpty)
    }

    // Queries over TCP count against the forwarder's budget: past 64 in flight, SERVFAIL.
    @Test func answersStreamQueriesPastTheBudgetWithServerFailure() async {
        let silent = SilentResolver()
        let rig = FilterRig(policy: .open, resolver: silent)
        rig.lease()
        let failures = Locked(0)
        for index in 0..<70 {
            rig.filter.answerStream(TestFrames.query("n\(index).example.com")) { answer in
                if let message = try? DNSMessage.parse(answer), message.responseCode == 2 {
                    failures.set(failures.value + 1)
                }
            }
        }
        #expect(silent.count == DNSForwarder.inFlightLimit)
        #expect(failures.value == 70 - DNSForwarder.inFlightLimit)
    }

    // A lookup answered after the stop commits nothing; one answered before is in the last batch (ADR-0086 decision 7).
    @Test func lookupsThatAnswerAfterTheStopCommitNothing() async {
        let resolver = HeldResolver()
        let rig = FilterRig(policy: Self.policy(.allowlist, "example.com", "*.example.com"), resolver: resolver)
        rig.lease()
        func request(_ origin: String, to remote: String, from port: UInt16) -> Locked<Bool?> {
            let passes = Locked<Bool?>(nil)
            let entry = DivertEntry(
                remote: TestFrames.address(remote), remotePort: 80, kind: .http, rule: nil, name: nil,
                remoteIsMac: false)
            rig.filter.checkRequest(origin: origin, entry: entry, guest: TestFrames.guest4, port: port) {
                passes.set($0)
            }
            return passes
        }
        let before = request("example.com", to: "93.184.215.14", from: 40000)
        resolver.answerAll(with: [93, 184, 215, 14])
        #expect(before.value == true)

        let query = TestFrames.query("www.example.com")
        rig.send(TestFrames.udp(from: TestFrames.guest6, to: TestFrames.gateway6, destinationPort: 53, payload: query))
        let streamAnswered = Locked(false)
        rig.filter.answerStream(TestFrames.query("api.example.com")) { _ in streamAnswered.set(true) }
        let after = request("cdn.example.com", to: "93.184.215.15", from: 40001)
        #expect(resolver.count == 3, "a query over UDP, one over TCP and a port-80 request wait")
        rig.filter.stop()
        var records: [EgressRecord] = []
        for await batch in rig.filter.records {
            records += batch
        }
        #expect(records.contains { $0.type == .connection && $0.name == "example.com" && $0.decision == .allowed })

        resolver.answerAll(with: [93, 184, 215, 15])
        rig.filter.queue.sync {}
        #expect(after.value == false)
        #expect(!streamAnswered.value)
        let left = rig.filter.state.withLock { state in
            (
                records: state.pending.count, toGuest: state.toGuest.count,
                names: state.names.names(for: TestFrames.address("93.184.215.15"), at: rig.clock.now)
            )
        }
        #expect(left.records == 0, "no record past the last batch")
        #expect(left.toGuest == 0, "no reply for the guest")
        #expect(left.names.isEmpty, "no name bound")
    }
}

// A resolver that never answers, as one whose queries are under way.
final class SilentResolver: NameResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0

    var count: Int { lock.withLock { asked } }

    func resolve(_ name: AskedName, type: UInt16, answer: @escaping @Sendable (NameResolution) -> Void) {
        lock.withLock { asked += 1 }
    }
}

// Answers wait for the test, as the Mac's resolver's do for up to 4 seconds; they are kept behind the lock.
final class HeldResolver: NameResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [(name: String, answer: @Sendable (NameResolution) -> Void)] = []

    var count: Int { lock.withLock { waiting.count } }

    func resolve(_ name: AskedName, type: UInt16, answer: @escaping @Sendable (NameResolution) -> Void) {
        lock.withLock { waiting.append((name.text, answer)) }
    }

    func answerAll(with address: [UInt8]) {
        let all = lock.withLock {
            defer { waiting = [] }
            return waiting
        }
        for query in all {
            query.answer(.records([ResolvedRecord(name: query.name, type: 1, ttl: 60, data: address)]))
        }
    }
}

final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value { lock.withLock { stored } }

    func set(_ value: Value) {
        lock.withLock { stored = value }
    }
}
