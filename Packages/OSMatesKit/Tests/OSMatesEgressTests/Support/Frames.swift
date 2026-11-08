import Foundation
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesEgress

// Frames as a guest and the network send them, with correct lengths and checksums unless a test breaks them.
enum TestFrames {
    static let guestMAC = MAC(value: 0x02_00_00_00_00_05)
    static let macMAC = MAC(value: 0xD2_11_E5_21_ED_65)
    static let peerMAC = MAC(value: 0x02_00_00_00_00_09)
    static let guest4 = HostAddress.v4(0xC0A8_4102)
    static let gateway4 = HostAddress.v4(0xC0A8_4101)
    static let peer4 = HostAddress.v4(0xC0A8_4109)
    static let guest6 = HostAddress.v6(IPv6Bits(high: 0xFD00_0000_0000_0001, low: 5))
    static let gateway6 = HostAddress.v6(IPv6Bits(high: 0xFD00_0000_0000_0001, low: 1))
    static let linkLocal6 = HostAddress.v6(IPv6Bits(high: 0xFE80_0000_0000_0000, low: 5))
    static let prefix6 = fixture(IPRange("fd00:0:0:1::/64"))

    // Text a test writes by hand; a typo stops the run.
    static func fixture<Value>(_ value: Value?, _ line: UInt = #line) -> Value {
        guard let value else { fatalError("Frames.swift:\(line) is not a valid fixture") }
        return value
    }

    static func address(_ text: String) -> HostAddress {
        HostAddress(fixture(IPAddress(text)))
    }

    // The Mac's addresses: lo0's with two aliases, the network's bridge, en0 on a LAN and a VPN's utun.
    static let lo0 = [
        interface("lo0", "127.0.0.1/8", loopback: true), interface("lo0", "::1/128", loopback: true),
        interface("lo0", "fe80::1/64", loopback: true), interface("lo0", "10.254.254.254/32", loopback: true),
        interface("lo0", "fd00::1/128", loopback: true),
    ]
    static let bridge = [
        interface("bridge100", "192.168.65.1/24"), interface("bridge100", "fd00:0:0:1::1/64"),
        interface("bridge100", "fe80::b/64"),
    ]
    static let others = [
        interface("en0", "192.168.50.54/24"), interface("en0", "fe80::1234/64"),
        interface("utun3", "10.8.0.2/32", pointToPoint: true),
    ]
    static let hostInterfaces = lo0 + bridge + others
    static let macLAN = address("192.168.50.54")
    static let macUtun = address("10.8.0.2")
    static let bridgeLinkLocal = address("fe80::b")

    static func interface(_ name: String, _ text: String, loopback: Bool = false, pointToPoint: Bool = false)
        -> HostInterfaceRange
    {
        fixture(HostInterfaceRange(interface: name, text, isLoopback: loopback, isPointToPoint: pointToPoint))
    }

    static let network = EgressFilter.Network(
        guestMAC: fixture(MACAddress("02:00:00:00:00:05")), gateway: IPv4Address("192.168.65.1"),
        subnet: IPv4Subnet("192.168.65.0/24"), gatewayIPv6: IPv6Address("fd00:0:0:1::1"), ipv6Prefix: prefix6,
        hostRead: HostAddressRead(sequence: 1, interfaces: hostInterfaces), identity: TestClock())

    static func ethernet(source: MAC, destination: MAC, type: UInt16) -> [UInt8] {
        var bytes: [UInt8] = []
        for mac in [destination, source] {
            for index in 0..<6 { bytes.append(UInt8(truncatingIfNeeded: mac.value >> UInt64(40 - 8 * index))) }
        }
        return bytes + [UInt8(type >> 8), UInt8(type & 0xFF)]
    }

    static func bytes(_ address: HostAddress) -> [UInt8] {
        switch address {
        case .v4(let value): (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * $0)) }
        case .v6(let bits): bits.bytes
        }
    }

    struct TCP {
        var sourcePort: UInt16 = 40000
        var destinationPort: UInt16 = 443
        var sequence: UInt32 = 1000
        var acknowledgment: UInt32 = 0
        var flags: TCPFlags = [.syn]
        var options: [UInt8] = []
        var payload: [UInt8] = []
    }

    static func tcp(
        from source: HostAddress = guest4, to destination: HostAddress, _ tcp: TCP, sourceMAC: MAC = guestMAC,
        destinationMAC: MAC = macMAC, ipOptions: [UInt8] = [], fragment: UInt16 = 0, extensionHeaders: Bool = false
    ) -> [UInt8] {
        var options = tcp.options
        while options.count % 4 != 0 { options.append(1) }
        var segment: [UInt8] = []
        segment += [UInt8(tcp.sourcePort >> 8), UInt8(tcp.sourcePort & 0xFF)]
        segment += [UInt8(tcp.destinationPort >> 8), UInt8(tcp.destinationPort & 0xFF)]
        segment += word(tcp.sequence) + word(tcp.acknowledgment)
        segment += [UInt8((5 + options.count / 4) << 4), tcp.flags.rawValue, 0xFF, 0xFF, 0, 0, 0, 0]
        segment += options + tcp.payload
        return packet(
            from: source, to: destination, protocolNumber: IPProtocol.tcp, transport: segment, sourceMAC: sourceMAC,
            destinationMAC: destinationMAC, ipOptions: ipOptions, fragment: fragment, extensionHeaders: extensionHeaders
        )
    }

    static func udp(
        from source: HostAddress = guest4, to destination: HostAddress, sourcePort: UInt16 = 50000,
        destinationPort: UInt16, payload: [UInt8], sourceMAC: MAC = guestMAC, destinationMAC: MAC = macMAC
    ) -> [UInt8] {
        let length = 8 + payload.count
        let datagram =
            [
                UInt8(sourcePort >> 8), UInt8(sourcePort & 0xFF), UInt8(destinationPort >> 8),
                UInt8(destinationPort & 0xFF),
            ]
            + [UInt8(length >> 8), UInt8(length & 0xFF), 0, 0] + payload
        return packet(
            from: source, to: destination, protocolNumber: IPProtocol.udp, transport: datagram, sourceMAC: sourceMAC,
            destinationMAC: destinationMAC)
    }

    static func echo(from source: HostAddress = guest4, to destination: HostAddress, identifier: UInt16 = 7) -> [UInt8]
    {
        let ipv6 = destination.isIPv6
        let message: [UInt8] = [ipv6 ? 128 : 8, 0, 0, 0, UInt8(identifier >> 8), UInt8(identifier & 0xFF), 0, 1]
        return packet(
            from: source, to: destination, protocolNumber: ipv6 ? IPProtocol.icmpv6 : IPProtocol.icmp,
            transport: message,
            sourceMAC: guestMAC, destinationMAC: macMAC)
    }

    // Neighbor and router discovery carry hop limit 255 (RFC 4861 6.1.1).
    static func icmpv6(
        type: UInt8, from source: HostAddress = linkLocal6, to destination: HostAddress, body: [UInt8],
        sourceMAC: MAC = guestMAC, destinationMAC: MAC, hopLimit: UInt8 = 255
    ) -> [UInt8] {
        packet(
            from: source, to: destination, protocolNumber: IPProtocol.icmpv6, transport: [type, 0, 0, 0] + body,
            sourceMAC: sourceMAC, destinationMAC: destinationMAC, hopLimit: hopLimit)
    }

    // An MLDv2 report from the guest's link-local address to ff02::16, with the hop-by-hop Router Alert MLD needs
    // (RFC 3810 5.2).
    static func listenerReport(hopLimit: UInt8 = 1) -> [UInt8] {
        var frame = ethernet(source: guestMAC, destination: MAC(value: 0x3333_0000_0016), type: EtherType.ipv6)
        let group = bytes(address("ff02::fb"))
        let report: [UInt8] = [143, 0, 0, 0, 0, 0, 0, 1, 4, 0, 0, 0] + group
        let hopByHop: [UInt8] = [IPProtocol.icmpv6, 0, 5, 2, 0, 0, 1, 0]
        let length = hopByHop.count + report.count
        frame += [0x60, 0, 0, 0, UInt8(length >> 8), UInt8(length & 0xFF), IPProtocol.hopByHop, hopLimit]
        frame += bytes(linkLocal6) + bytes(address("ff02::16")) + hopByHop + report
        frame.withUnsafeMutableBytes { buffer in
            if let parsed = FrameParser.parse(UnsafeRawBufferPointer(buffer)), let ip = parsed.ip {
                Checksum.complete(buffer, ip)
            }
        }
        return frame
    }

    // An ICMP or ICMPv6 error from `router` about `frame`, which the guest sent: its IP header and 8 bytes after it.
    static func error(about frame: [UInt8], from router: HostAddress, type: UInt8, code: UInt8 = 0) -> [UInt8] {
        let ipv6 = router.isIPv6
        let quoted = Array(frame[14..<min(frame.count, 14 + (ipv6 ? 48 : 28))])
        return packet(
            from: router, to: ipv6 ? guest6 : guest4, protocolNumber: ipv6 ? IPProtocol.icmpv6 : IPProtocol.icmp,
            transport: [type, code, 0, 0, 0, 0, 0x05, 0x00] + quoted, sourceMAC: macMAC, destinationMAC: guestMAC)
    }

    static func arp(
        operation: UInt16 = 1, senderMAC: MAC = guestMAC, sender: UInt32, target: UInt32, sourceMAC: MAC = guestMAC,
        destinationMAC: MAC = .broadcast, targetMAC: MAC = MAC(value: 0)
    ) -> [UInt8] {
        var bytes = ethernet(source: sourceMAC, destination: destinationMAC, type: EtherType.arp)
        bytes += [0, 1, 8, 0, 6, 4, UInt8(operation >> 8), UInt8(operation & 0xFF)]
        bytes += macBytes(senderMAC) + word(sender) + macBytes(targetMAC) + word(target)
        return bytes
    }

    // A DHCP server's reply: an offer or an ACK giving `address` to `client`, from the Mac unless the test says.
    static func dhcp(
        type: UInt8, address: UInt32, sourceMAC: MAC = macMAC, client: MAC = guestMAC,
        from server: HostAddress = gateway4,
        to destination: HostAddress = .v4(0xFFFF_FFFF), transactionID: UInt32 = 1
    ) -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 240)
        message[0] = 2
        message[1] = 1
        message[2] = 6
        message.replaceSubrange(4..<8, with: word(transactionID))
        message.replaceSubrange(16..<20, with: word(address))
        message.replaceSubrange(28..<34, with: macBytes(client))
        message.replaceSubrange(236..<240, with: [0x63, 0x82, 0x53, 0x63])
        message += [53, 1, type, 255]
        return udp(
            from: server, to: destination, sourcePort: 67, destinationPort: 68, payload: message,
            sourceMAC: sourceMAC, destinationMAC: destination == .v4(0xFFFF_FFFF) ? .broadcast : guestMAC)
    }

    // A client's request to `server`, from the lease once the guest has one.
    static func dhcpRequest(
        from source: HostAddress = guest4, to server: HostAddress, destinationMAC: MAC = macMAC,
        transactionID: UInt32 = 1, type: UInt8 = 3, clientAddress: UInt32? = nil,
        hops: UInt8 = 0, relayAddress: UInt32 = 0, options: [UInt8] = []
    ) -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 240)
        message[0] = 1
        message[1] = 1
        message[2] = 6
        message[3] = hops
        message.replaceSubrange(4..<8, with: word(transactionID))
        message.replaceSubrange(24..<28, with: word(relayAddress))
        message.replaceSubrange(28..<34, with: macBytes(guestMAC))
        message.replaceSubrange(236..<240, with: [0x63, 0x82, 0x53, 0x63])
        message.replaceSubrange(12..<16, with: clientAddress.map(word) ?? bytes(source))
        message += [53, 1, type] + options + [255]
        return udp(
            from: source, to: server, sourcePort: 68, destinationPort: 67, payload: message,
            destinationMAC: destinationMAC)
    }

    static func dhcpDiscover() -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 240)
        message[0] = 1
        message[1] = 1
        message[2] = 6
        message.replaceSubrange(28..<34, with: macBytes(guestMAC))
        message.replaceSubrange(236..<240, with: [0x63, 0x82, 0x53, 0x63])
        message += [53, 1, 1, 255]
        return udp(
            from: .v4(0), to: .v4(0xFFFF_FFFF), sourcePort: 68, destinationPort: 67, payload: message,
            destinationMAC: .broadcast)
    }

    static func packet(
        from source: HostAddress, to destination: HostAddress, protocolNumber: UInt8, transport: [UInt8],
        sourceMAC: MAC, destinationMAC: MAC, ipOptions: [UInt8] = [], fragment: UInt16 = 0,
        extensionHeaders: Bool = false, hopLimit: UInt8 = 64
    ) -> [UInt8] {
        var frame: [UInt8]
        if source.isIPv6 {
            frame = ethernet(source: sourceMAC, destination: destinationMAC, type: EtherType.ipv6)
            let headers: [UInt8] = extensionHeaders ? [protocolNumber, 0, 0, 0, 0, 0, 0, 0] : []
            let length = headers.count + transport.count
            frame += [0x60, 0, 0, 0, UInt8(length >> 8), UInt8(length & 0xFF)]
            frame += [extensionHeaders ? IPProtocol.destinationOptions : protocolNumber, hopLimit]
            frame += bytes(source) + bytes(destination) + headers + transport
        } else {
            frame = ethernet(source: sourceMAC, destination: destinationMAC, type: EtherType.ipv4)
            var options = ipOptions
            while options.count % 4 != 0 { options.append(0) }
            let headerLength = 20 + options.count
            let total = headerLength + transport.count
            frame += [UInt8(0x40 | headerLength / 4), 0, UInt8(total >> 8), UInt8(total & 0xFF), 0, 1]
            frame += [UInt8(fragment >> 8), UInt8(fragment & 0xFF), hopLimit, protocolNumber, 0, 0]
            frame += bytes(source) + bytes(destination) + options + transport
        }
        frame.withUnsafeMutableBytes { buffer in
            if let parsed = FrameParser.parse(UnsafeRawBufferPointer(buffer)), let ip = parsed.ip {
                Checksum.complete(buffer, ip)
            }
        }
        return frame
    }

    static func word(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * $0)) }
    }

    static func macBytes(_ mac: MAC) -> [UInt8] {
        (0..<6).map { UInt8(truncatingIfNeeded: mac.value >> UInt64(40 - 8 * $0)) }
    }

    static func parsed(_ frame: [UInt8]) -> ParsedFrame? {
        frame.withUnsafeBytes { FrameParser.parse($0) }
    }

    // A DNS query of one question, with an OPT of `edns` bytes when given.
    static func query(_ name: String, type: UInt16 = 1, id: UInt16 = 0x1234, edns: UInt16? = nil) -> [UInt8] {
        let message = DNSMessage(
            id: id, flags: 0x0100, questions: [DNSMessage.Question(name: name, type: type, recordClass: 1)],
            answers: [], authority: [], additional: [],
            edns: edns.map { DNSMessage.EDNS(payloadSize: $0, version: 0, dnssecOK: false, options: []) })
        return message.encoded()
    }

    static func answer(
        to query: [UInt8], records: [DNSMessage.Record], code: UInt8 = 0, authority: [DNSMessage.Record] = []
    ) -> [UInt8] {
        guard var message = try? DNSMessage.parse(query) else { fatalError("not a query: \(query)") }
        message.flags = 0x8180 | UInt16(code)
        message.answers = records
        message.authority = authority
        return message.encoded()
    }

    static func a(_ name: String, _ address: String, ttl: UInt32 = 3600) -> DNSMessage.Record {
        DNSMessage.Record(name: name, type: 1, recordClass: 1, ttl: ttl, data: bytes(TestFrames.address(address)))
    }

    static func aaaa(_ name: String, _ address: String, ttl: UInt32 = 3600) -> DNSMessage.Record {
        DNSMessage.Record(name: name, type: 28, recordClass: 1, ttl: ttl, data: bytes(TestFrames.address(address)))
    }

    static func cname(_ name: String, _ target: String) -> DNSMessage.Record {
        DNSMessage.Record(name: name, type: 5, recordClass: 1, ttl: 600, data: [], target: target)
    }

    // A ClientHello naming `serverName`, in one record, or split into records of `recordSize`.
    static func clientHello(serverName: String?, recordSize: Int? = nil, encrypted: Bool = false, padding: Int = 0)
        -> [UInt8]
    {
        var extensions: [UInt8] = []
        if let serverName {
            let name = Array(serverName.utf8)
            let list = [0] + length16(name.count) + name
            let body = length16(list.count) + list
            extensions += [0, 0] + length16(body.count) + body
        }
        if encrypted {
            extensions += [0xFE, 0x0D] + length16(4) + [0, 0, 1, 2]
        }
        if padding > 0 {
            extensions += [0x00, 0x15] + length16(padding) + [UInt8](repeating: 0, count: padding)
        }
        var hello: [UInt8] = [3, 3] + [UInt8](repeating: 7, count: 32) + [0]
        hello += length16(2) + [0x13, 0x01] + [1, 0]
        hello += length16(extensions.count) + extensions
        let handshake = [1, 0, UInt8(hello.count >> 8), UInt8(hello.count & 0xFF)] + hello
        let size = recordSize ?? handshake.count
        var records: [UInt8] = []
        var offset = 0
        while offset < handshake.count {
            let chunk = Array(handshake[offset..<min(offset + size, handshake.count)])
            records += [22, 3, 1] + length16(chunk.count) + chunk
            offset += size
        }
        return records
    }

    static func length16(_ value: Int) -> [UInt8] {
        [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }
}

// An upstream link that keeps what the filter sends and hands over what a test queues.
final class FakeLink: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [[UInt8]] = []
    private var waiting: [[UInt8]] = []
    private var handler: (@Sendable () -> Void)?
    private(set) var stopped = false

    var link: FrameLink {
        FrameLink(
            maximumFrameSize: 65550,
            write: { [self] frames in lock.withLock { sent += frames.map(Array.init) } },
            read: { [self] buffers in
                lock.withLock {
                    var lengths: [Int] = []
                    while !waiting.isEmpty, lengths.count < buffers.count {
                        let frame = waiting.removeFirst()
                        frame.withUnsafeBytes { buffers[lengths.count].copyMemory(from: $0) }
                        lengths.append(frame.count)
                    }
                    return lengths
                }
            },
            onReadable: { [self] handler in lock.withLock { self.handler = handler } },
            stop: { [self] in lock.withLock { stopped = true } })
    }

    var frames: [[UInt8]] {
        lock.withLock { sent }
    }

    func clear() {
        lock.withLock { sent = [] }
    }

    func queue(_ frame: [UInt8]) {
        lock.withLock { waiting.append(frame) }
    }
}

// The Mac's resolver as a table, which counts its queries.
final class FakeResolver: NameResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: NameResolution] = [:]
    private(set) var asked: [String] = []

    func set(_ name: String, type: UInt16 = 1, _ resolution: NameResolution) {
        lock.withLock { answers["\(name) \(type)"] = resolution }
    }

    var queries: [String] {
        lock.withLock { asked }
    }

    func resolve(_ name: AskedName, type: UInt16, answer: @escaping @Sendable (NameResolution) -> Void) {
        let resolution = lock.withLock {
            asked.append("\(name.text) \(type)")
            return answers["\(name.text) \(type)"] ?? .noSuchRecord
        }
        answer(resolution)
    }
}

// A guest on a filtered link: frames go through the port, and what comes back is read as the guest would.
final class FilterRig: @unchecked Sendable {
    let link = FakeLink()
    let resolver: FakeResolver
    let routeMTU: FakeHostRouteMTU
    let clock = TestClock()
    let filter: EgressFilter
    let port: FrameLink

    // Without a policy the filter is as it starts: nothing allowed. `monitorRead` reaches the filter before the port.
    init(
        policy: EgressPolicy?, network: EgressFilter.Network = TestFrames.network,
        resolver: any NameResolving = FakeResolver(), routeMTU: FakeHostRouteMTU = FakeHostRouteMTU(),
        monitorRead: HostAddressRead? = nil
    ) {
        self.resolver = resolver as? FakeResolver ?? FakeResolver()
        self.routeMTU = routeMTU
        filter = EgressFilter(
            machine: VirtualMachineID(), resolver: resolver, routeMTU: routeMTU, clock: { [clock] in clock.now },
            listens: false)
        if let policy {
            filter.apply(policy)
        }
        if let monitorRead {
            filter.updateHostAddresses(monitorRead)
        }
        let made = filter.port(network: network, upstream: link.link)
        made.activate()
        port = made.link
        filter.listenerReady(port: 47980, ipv6: false, generation: filter.generation)
        filter.listenerReady(port: 47981, ipv6: true, generation: filter.generation)
    }

    // The DHCP exchange that gives the guest its lease and pins the Mac's MAC.
    func lease(_ address: UInt32 = 0xC0A8_4102) {
        _ = send(TestFrames.dhcpRequest(from: .v4(0), to: .v4(0xFFFF_FFFF), destinationMAC: .broadcast))
        link.queue(TestFrames.dhcp(type: 5, address: address))
        _ = fromNetwork()
        link.clear()
    }

    // What the filter sent upstream for these frames.
    @discardableResult
    func send(_ frames: [[UInt8]]) -> [[UInt8]] {
        link.clear()
        let pointers = frames.map { frame in
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: frame.count, alignment: 1)
            frame.withUnsafeBytes { buffer.copyMemory(from: $0) }
            return UnsafeRawBufferPointer(buffer)
        }
        defer { for pointer in pointers { pointer.deallocate() } }
        port.write(pointers)
        return link.frames
    }

    @discardableResult
    func send(_ frame: [UInt8]) -> [[UInt8]] {
        send([frame])
    }

    // What the guest reads: the filter's own frames, then the network's it lets through.
    func fromNetwork(_ queued: [[UInt8]] = []) -> [[UInt8]] {
        for frame in queued { link.queue(frame) }
        let buffers = (0..<16).map { _ in UnsafeMutableRawBufferPointer.allocate(byteCount: 65550, alignment: 1) }
        defer { for buffer in buffers { buffer.deallocate() } }
        let lengths = port.read(buffers)
        return lengths.enumerated().map { index, length in Array(buffers[index][0..<length]) }
    }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1_000_000_000_000

    var now: UInt64 { lock.withLock { value } }

    func advance(seconds: Double) {
        lock.withLock { value += UInt64(seconds * 1_000_000_000) }
    }
}
