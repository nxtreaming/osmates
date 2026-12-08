import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesEgress

@Suite struct FrameParserTests {
    @Test func parsesEthernetARPIPv4IPv6TCPUDPICMP() throws {
        let tcp = try #require(TestFrames.parsed(EgressFilterTests.tcpFrame(to: EgressFilterTests.remote4, port: 443)))
        #expect(tcp.tcp?.destinationPort == 443)
        #expect(tcp.ip?.source == TestFrames.guest4)
        let udp = try #require(
            TestFrames.parsed(TestFrames.udp(to: TestFrames.gateway4, destinationPort: 53, payload: [1, 2, 3])))
        #expect(udp.udp?.destinationPort == 53)
        #expect(udp.ip?.payloadLength == 3)
        let echo = try #require(
            TestFrames.parsed(TestFrames.echo(from: TestFrames.guest6, to: EgressFilterTests.remote6, identifier: 9)))
        #expect(echo.icmp?.identifier == 9)
        #expect(echo.isICMPv6)
        let arp = try #require(TestFrames.parsed(TestFrames.arp(sender: 1, target: 2)))
        guard case .arp(let header) = arp.content else {
            Issue.record("not ARP")
            return
        }
        #expect(header.targetAddress == 2)
    }

    @Test func walksIPv6ExtensionHeaders() throws {
        let frame = TestFrames.tcp(
            from: TestFrames.guest6, to: EgressFilterTests.remote6, TestFrames.TCP(destinationPort: 22),
            extensionHeaders: true)
        let parsed = try #require(TestFrames.parsed(frame))
        #expect(parsed.ip?.hasOptions == true)
        #expect(parsed.tcp?.destinationPort == 22)
    }

    @Test func readsTCPOptionsAndFastOpen() throws {
        let frame = TestFrames.tcp(
            to: EgressFilterTests.remote4, TestFrames.TCP(options: [2, 4, 5, 0xB4, 34, 2], payload: [1, 2, 3]))
        let parsed = try #require(TestFrames.parsed(frame))
        #expect(parsed.tcp?.hasFastOpen == true)
        #expect(parsed.ip?.payloadLength == 3)
    }

    // Lengths that lie, cut frames and loops: each refused or read within its bounds.
    @Test func refusesTruncatedAndLyingLengths() {
        let valid = [
            EgressFilterTests.tcpFrame(to: EgressFilterTests.remote4, port: 443),
            EgressFilterTests.tcpFrame(to: EgressFilterTests.remote6, port: 443),
            TestFrames.udp(to: TestFrames.gateway4, destinationPort: 53, payload: TestFrames.query("example.com")),
            TestFrames.echo(to: EgressFilterTests.remote4), TestFrames.arp(sender: 1, target: 2),
            TestFrames.dhcpDiscover(),
        ]
        var malformed: [[UInt8]] = []
        for frame in valid {
            for cut in [0, 1, 13, 14, 20, 33, 34, 40, 53, 54, 60] where cut < frame.count {
                malformed.append(Array(frame.prefix(cut)))
            }
        }
        var lying = valid[0]
        lying[16] = 0xFF
        malformed.append(lying)
        var shortHeader = valid[0]
        shortHeader[14] = 0x44
        malformed.append(shortHeader)
        var tcpOffset = valid[0]
        tcpOffset[46] = 0xF0
        malformed.append(tcpOffset)
        var ipv6Length = valid[1]
        ipv6Length[18] = 0xFF
        malformed.append(ipv6Length)
        for frame in malformed {
            let parsed = TestFrames.parsed(frame)
            if let ip = parsed?.ip {
                #expect(ip.offset + ip.totalLength <= frame.count)
                #expect(ip.payloadOffset + ip.payloadLength <= frame.count)
            }
        }
        #expect(malformed.count >= 40)
        var generator = SeededGenerator(seed: 0x05F0_5EED)
        for index in 0..<10_000 {
            var frame = valid[index % valid.count]
            for _ in 0..<Int.random(in: 1...6, using: &generator) {
                let position = Int.random(in: 0..<frame.count, using: &generator)
                frame[position] = UInt8.random(in: 0...255, using: &generator)
            }
            if Bool.random(using: &generator) {
                frame = Array(frame.prefix(Int.random(in: 0...frame.count, using: &generator)))
            }
            if let ip = TestFrames.parsed(frame)?.ip {
                #expect(ip.payloadOffset + ip.payloadLength <= frame.count)
                if ip.payloadLength > 0 {
                    _ = TLSClientHello.read(Array(frame[ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)]))
                }
            }
        }
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        var value = state
        value ^= value >> 33
        value = value &* 0xFF51_AFD7_ED55_8CCD
        return value ^ (value >> 33)
    }
}

@Suite struct DNSMessageTests {
    @Test func parsesQueriesWithCompressionAndEDNS() throws {
        let query = try DNSMessage.parse(TestFrames.query("www.example.com", edns: 4096))
        #expect(query.questions.first?.name == "www.example.com")
        #expect(query.edns?.payloadSize == 4096)
        // An answer whose name points back at the question's.
        var bytes = TestFrames.query("example.com")
        bytes[6] = 0
        bytes[7] = 1
        bytes += [0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 93, 184, 215, 14]
        let message = try DNSMessage.parse(bytes)
        #expect(message.answers.first?.name == "example.com")
    }

    @Test func refusesPointerLoopsOverlongNamesAndCountsPastTheEnd() {
        var loop = TestFrames.query("example.com")
        loop[12] = 0xC0
        loop[13] = 12
        #expect(throws: DNSMessage.ParseError.self) { try DNSMessage.parse(loop) }
        var counts = TestFrames.query("example.com")
        counts[7] = 200
        #expect(throws: DNSMessage.ParseError.self) { try DNSMessage.parse(counts) }
        let long = (0..<5).map { _ in String(repeating: "a", count: 60) }.joined(separator: ".")
        var overlong = TestFrames.query("x")
        overlong.replaceSubrange(12..<15, with: DNSMessage.Writer.encodedName(long))
        #expect(throws: DNSMessage.ParseError.self) { try DNSMessage.parse(overlong) }
        var generator = SeededGenerator(seed: 53)
        let seed = TestFrames.answer(
            to: TestFrames.query("www.example.com", edns: 1232),
            records: [TestFrames.cname("www.example.com", "edge.net"), TestFrames.a("edge.net", "1.2.3.4")])
        for _ in 0..<5_000 {
            var bytes = seed
            for _ in 0..<3 {
                bytes[Int.random(in: 0..<bytes.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
            }
            _ = try? DNSMessage.parse(Array(bytes.prefix(Int.random(in: 0...bytes.count, using: &generator))))
        }
    }

    @Test func buildsNXDOMAINWithEDE15WhenAsked() throws {
        let query = try DNSMessage.parse(TestFrames.query("example.org", edns: 1232))
        let answer = try DNSMessage.parse(DNSMessage.answer(to: query, code: 3, extendedError: 15).encoded())
        #expect(answer.responseCode == 3)
        #expect(answer.edns?.extendedErrors == [15])
    }

    @Test func aQueryWithoutEDNSGetsNoOPT() throws {
        let query = try DNSMessage.parse(TestFrames.query("example.org"))
        let answer = try DNSMessage.parse(DNSMessage.answer(to: query, code: 3, extendedError: 15).encoded())
        #expect(answer.edns == nil)
    }

    @Test func aQueryOfAnotherVersionGetsBADVERS() throws {
        var query = try DNSMessage.parse(TestFrames.query("example.org", edns: 1232))
        query.edns?.version = 1
        let answer = try DNSMessage.parse(DNSMessage.answer(to: query, code: 0).encoded())
        #expect(answer.edns?.extendedCode == 1)
    }

    @Test func negativeAnswersCarryNoSOA() throws {
        let query = try DNSMessage.parse(TestFrames.query("example.org"))
        #expect(DNSMessage.answer(to: query, code: 3).authority.isEmpty)
    }

    // Every name is written once and pointed to after (RFC 1035 4.1.4): the question, owners, and the names in NS,
    // CNAME, MX and SOA data, which read back the same.
    @Test func compressesNamesAndReadsThemBack() throws {
        var message = try DNSMessage.parse(TestFrames.query("www.example.com"))
        message.flags = 0x8180
        var mx = DNSMessage.Record(name: "www.example.com", type: 15, recordClass: 1, ttl: 60)
        mx.pieces = [.bytes([0, 10]), .name("mail.example.com")]
        var ns = DNSMessage.Record(name: "example.com", type: 2, recordClass: 1, ttl: 60)
        ns.pieces = [.name("ns1.example.com")]
        message.answers = [TestFrames.cname("www.example.com", "edge.example.com"), mx]
        message.authority = [ns]
        let encoded = message.encoded()
        let again = try DNSMessage.parse(encoded)
        #expect(again.answers == message.answers && again.authority == message.authority)
        #expect(encoded.count < 12 + 17 * 6, "names after the first point back: \(encoded.count) bytes")
        #expect(encoded.count(where: { $0 & 0xC0 == 0xC0 }) >= 5)
    }

    @Test func truncatesToTheOfferedSize() throws {
        let records = (0..<60).map { TestFrames.a("example.com", "1.2.3.\($0)") }
        let bytes = TestFrames.answer(to: TestFrames.query("example.com"), records: records)
        let message = try DNSMessage.parse(bytes)
        let cut = message.encoded(limit: 512)
        #expect(cut.count <= 512)
        #expect(try DNSMessage.parse(cut).isTruncated)
    }
}

@Suite struct TLSHoldTests {
    @Test func readsTheServerName() {
        #expect(
            TLSClientHello.read(TestFrames.clientHello(serverName: "example.com"))
                == .hello(serverName: "example.com", encrypted: false))
    }

    @Test func readsAHelloAcrossTwoRecordsAndThreeSegments() {
        let hello = TestFrames.clientHello(serverName: "example.com", recordSize: 900, padding: 1800)
        #expect(hello.count > 1800)
        #expect(TLSClientHello.read(Array(hello.prefix(600))) == .needMore)
        #expect(TLSClientHello.read(Array(hello.prefix(1200))) == .needMore)
        #expect(TLSClientHello.read(hello) == .hello(serverName: "example.com", encrypted: false))
    }

    @Test func takesTheOuterNameOfAnEncryptedHello() {
        #expect(
            TLSClientHello.read(TestFrames.clientHello(serverName: "public.example", encrypted: true))
                == .hello(serverName: "public.example", encrypted: true))
    }

    @Test func reportsAHelloWithoutAName() {
        #expect(
            TLSClientHello.read(TestFrames.clientHello(serverName: nil)) == .hello(serverName: nil, encrypted: false))
    }

    @Test func refusesLengthsPastTheHello() {
        var hello = TestFrames.clientHello(serverName: "example.com")
        hello[hello.count - 20] = 0xFF
        #expect(TLSClientHello.read(hello) != .hello(serverName: "example.com", encrypted: false))
        #expect(TLSClientHello.read(Array("GET / HTTP/1.1\r\n".utf8)) == .notHello)
    }

    @Test func keepsHeldBytesUntilAcknowledged() {
        var hold = TLSHold(start: 1001, since: 0)
        let data: [UInt8] = [1, 2, 3, 4]
        let other: [UInt8] = [1, 9, 3, 4]
        let gap = [UInt8](repeating: 0, count: 4)
        let first = data.withUnsafeBytes { hold.take($0, at: 1001, frame: $0) }
        let again = data.withUnsafeBytes { hold.take($0, at: 1001, frame: $0) }
        let changed = other.withUnsafeBytes { hold.take($0, at: 1001, frame: $0) }
        let past = gap.withUnsafeBytes { hold.take($0, at: 1010, frame: $0) }
        #expect(first == .added)
        #expect(again == .repeated)
        #expect(changed == .conflicting)
        #expect(past == .conflicting)
        #expect(data.withUnsafeBytes { hold.matches($0, at: 1001) })
        #expect(!other.withUnsafeBytes { hold.matches($0, at: 1001) })
    }

    // One-byte segments count as their frames, at most 64 a hold.
    @Test func capsTheFramesOfAHold() {
        var hold = TLSHold(start: 1, since: 0)
        for index in 0..<TLSHold.frameLimit {
            let taken = [UInt8(index)].withUnsafeBytes { hold.take($0, at: UInt32(1 + index), frame: $0) }
            #expect(taken == .added)
        }
        let past = [UInt8(9)].withUnsafeBytes { hold.take($0, at: UInt32(1 + TLSHold.frameLimit), frame: $0) }
        #expect(past == .tooLarge)
        #expect(hold.stored == 2 * TLSHold.frameLimit)
    }

    @Test func stripsFastOpenData() throws {
        let frame = TestFrames.tcp(
            to: EgressFilterTests.remote4,
            TestFrames.TCP(options: [34, 10, 1, 2, 3, 4, 5, 6, 7, 8], payload: [1, 2, 3]))
        let parsed = try #require(TestFrames.parsed(frame))
        let stripped = frame.withUnsafeBytes { EgressFilter.withoutFastOpen($0, parsed.ip!, parsed.tcp!) }
        let again = try #require(TestFrames.parsed(stripped))
        #expect(again.tcp?.hasFastOpen == false)
        #expect(again.ip?.payloadLength == 0)
        #expect(stripped.withUnsafeBytes { Checksum.isValid($0, again.ip!) })
    }
}

@Suite struct HTTPRequestStreamTests {
    static func feed(_ text: String) throws(HTTPRequestStream.Refusal) -> [HTTPRequestStream.Event] {
        var stream = HTTPRequestStream()
        return try stream.feed(Array(text.utf8))
    }

    static func origins(_ events: [HTTPRequestStream.Event]) -> [String] {
        events.compactMap { if case .request(let origin, _) = $0 { origin } else { nil } }
    }

    @Test func readsHostAndAbsoluteForm() throws {
        #expect(Self.origins(try Self.feed("GET / HTTP/1.1\r\nHost: Example.COM:80\r\n\r\n")) == ["example.com"])
        #expect(Self.origins(try Self.feed("GET http://example.com/x HTTP/1.1\r\n\r\n")) == ["example.com"])
    }

    @Test func decidesOnTheAbsoluteTargetNotHost() {
        #expect(throws: HTTPRequestStream.Refusal.hostDiffersFromTarget) {
            try Self.feed("GET http://example.com/ HTTP/1.1\r\nHost: example.org\r\n\r\n")
        }
    }

    @Test func refusesTwoHostFields() {
        #expect(throws: HTTPRequestStream.Refusal.twoHosts) {
            try Self.feed("GET / HTTP/1.1\r\nHost: example.com\r\nHost: example.org\r\n\r\n")
        }
    }

    @Test func followsContentLengthAndChunkedToTheNextHead() throws {
        let text =
            "POST / HTTP/1.1\r\nHost: a.example\r\nContent-Length: 5\r\n\r\nhello"
            + "POST / HTTP/1.1\r\nHost: b.example\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX: y\r\n\r\n"
            + "GET / HTTP/1.1\r\nHost: c.example\r\n\r\n"
        #expect(Self.origins(try Self.feed(text)) == ["a.example", "b.example", "c.example"])
    }

    @Test func readsPipelinedRequestsInPieces() throws {
        var stream = HTTPRequestStream()
        var events: [HTTPRequestStream.Event] = []
        for byte in Array("GET / HTTP/1.1\r\nHost: a.example\r\n\r\nGET / HTTP/1.1\r\nHost: b.example\r\n\r\n".utf8) {
            events += try stream.feed([byte])
        }
        #expect(Self.origins(events) == ["a.example", "b.example"])
    }

    // A signed chunk size or length is no number of RFC 9112's, and would read as a negative size.
    @Test(arguments: [
        "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n-1\r\nabc",
        "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n+5\r\nabcde\r\n0\r\n\r\n",
        "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: +5\r\n\r\nabcde",
    ])
    func refusesSignedSizes(text: String) {
        #expect(throws: HTTPRequestStream.Refusal.malformed) { try Self.feed(text) }
    }

    // What a server could read other than the relay does: a target of another scheme, both framings, a bare LF or
    // CR, a NUL.
    @Test(arguments: [
        (
            "GET https://evil.example/ HTTP/1.1\r\nHost: allowed.example\r\n\r\n",
            HTTPRequestStream.Refusal.hostDiffersFromTarget
        ),
        ("GET evil.example HTTP/1.1\r\nHost: allowed.example\r\n\r\n", .malformed),
        ("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n", .lengthAndCoding),
        ("GET / HTTP/1.1\r\nHost: a\r\nX: y\n\nGET / HTTP/1.1\nHost: evil.example\r\n\r\n", .malformed),
        ("GET / HTTP/1.1\r\nHost: a\rX: y\r\n\r\n", .malformed),
        ("GET / HTTP/1.1\r\nHost: a\u{0}b\r\n\r\n", .malformed),
    ])
    func refusesWhatAServerCouldReadAnotherWay(text: String, refusal: HTTPRequestStream.Refusal) {
        #expect(throws: refusal) { try Self.feed(text) }
    }

    @Test func readsAnIPv6LiteralAndRefusesAColonThatIsNot() throws {
        #expect(Self.origins(try Self.feed("GET / HTTP/1.1\r\nHost: [fd00::1]:80\r\n\r\n")) == ["fd00::1"])
        #expect(throws: HTTPRequestStream.Refusal.malformed) {
            try Self.feed("GET http://example.com:8080:x/ HTTP/1.1\r\n\r\n")
        }
    }

    @Test func takesTheAuthorityOfAnySchemeAndAnAsteriskForOptions() throws {
        #expect(Self.origins(try Self.feed("GET https://example.com/ HTTP/1.1\r\n\r\n")) == ["example.com"])
        #expect(Self.origins(try Self.feed("OPTIONS * HTTP/1.1\r\nHost: example.com\r\n\r\n")) == ["example.com"])
    }

    @Test(arguments: [
        ("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\n\r\n", HTTPRequestStream.Refusal.connect),
        ("GET / HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\n\r\n", .upgrade),
        ("GET / HTTP/1.1\r\nHost: a\r\nUpgrade: h2c\r\n\r\n", .http2),
        ("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", .http2),
        ("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", .coding("gzip, chunked")),
    ])
    func refusesConnectUpgradeH2cAndOtherCodings(text: String, refusal: HTTPRequestStream.Refusal) {
        #expect(throws: refusal) { try Self.feed(text) }
    }

    @Test func waitsForTheEndOfTheHead() throws {
        #expect(try Self.feed("GET / HTTP/1.1\r\nHost: a.example\r\n").isEmpty)
    }

    @Test func refusesPast8KiB() {
        #expect(throws: HTTPRequestStream.Refusal.headTooLarge) {
            try Self.feed("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 9000))
        }
    }
}

@Suite struct ReplyFramesTests {
    @Test(arguments: [false, true]) func resetsAndUnreachablesCarryValidChecksums(ipv6: Bool) throws {
        let destination = ipv6 ? EgressFilterTests.remote6 : EgressFilterTests.remote4
        let syn = EgressFilterTests.tcpFrame(to: destination, port: 443)
        let parsed = try #require(TestFrames.parsed(syn))
        let reset = try #require(ReplyFrames.reset(answering: parsed))
        let resetParsed = try #require(TestFrames.parsed(reset))
        #expect(reset.withUnsafeBytes { Checksum.isValid($0, resetParsed.ip!) })
        let udp = TestFrames.udp(
            from: ipv6 ? TestFrames.guest6 : TestFrames.guest4, to: destination, destinationPort: 9, payload: [1, 2, 3])
        let udpParsed = try #require(TestFrames.parsed(udp))
        for (kind, code) in [(ReplyFrames.Unreachable.prohibited, ipv6 ? 1 : 13), (.port, ipv6 ? 4 : 3)] {
            let unreachable = try #require(
                udp.withUnsafeBytes { ReplyFrames.unreachable(kind, answering: $0, udpParsed) })
            let unreachableParsed = try #require(TestFrames.parsed(unreachable))
            #expect(unreachable.withUnsafeBytes { Checksum.isValid($0, unreachableParsed.ip!) })
            #expect(unreachableParsed.icmp?.type == (ipv6 ? 1 : 3) && unreachableParsed.icmp?.code == UInt8(code))
            // It quotes the offending header.
            let quote = Array(unreachable[(unreachableParsed.ip!.transportOffset + 8)...])
            #expect(Array(udp[14...].prefix(quote.count)) == quote)
        }
    }

    @Test func resetToASynFollowsRFC9293() throws {
        let syn = EgressFilterTests.tcpFrame(to: EgressFilterTests.remote4, port: 443, sequence: 41)
        let parsed = try #require(TestFrames.parsed(syn))
        let reset = try #require(TestFrames.parsed(ReplyFrames.reset(answering: parsed)!))
        #expect(reset.tcp?.sequence == 0)
        #expect(reset.tcp?.acknowledgment == 42)
        #expect(reset.tcp?.flags == [.rst, .ack])
    }

    @Test func noICMPErrorForAnICMPErrorMulticastOrLaterFragment() throws {
        let unreachable = TestFrames.packet(
            from: TestFrames.guest4, to: EgressFilterTests.remote4, protocolNumber: IPProtocol.icmp,
            transport: [3, 1, 0, 0, 0, 0, 0, 0], sourceMAC: TestFrames.guestMAC, destinationMAC: TestFrames.macMAC)
        let multicast = TestFrames.udp(
            to: TestFrames.address("224.0.0.251"), destinationPort: 5353, payload: [0],
            destinationMAC: MAC(value: 0x0100_5E00_00FB))
        let later = TestFrames.tcp(to: EgressFilterTests.remote4, TestFrames.TCP(), fragment: 0x0010)
        for frame in [unreachable, multicast, later] {
            let parsed = try #require(TestFrames.parsed(frame))
            #expect(frame.withUnsafeBytes { ReplyFrames.unreachable(.prohibited, answering: $0, parsed) } == nil)
        }
    }

    @Test func limitsInjectedRepliesPerSecond() {
        let rig = FilterRig(policy: .blocked)
        rig.lease()
        let frames = (0..<150).map { index in
            EgressFilterTests.tcpFrame(to: EgressFilterTests.remote4, port: UInt16(1000 + index))
        }
        rig.send(frames)
        var replies = 0
        while true {
            let batch = rig.fromNetwork()
            if batch.isEmpty { break }
            replies += batch.count
        }
        #expect(replies == 100)
    }
}

@Suite struct FlowTableTests {
    static func key(_ port: UInt16) -> FlowKey {
        FlowKey(
            protocolNumber: IPProtocol.tcp, guest: TestFrames.guest4, guestPort: port,
            remote: EgressFilterTests.remote4, remotePort: 443, remoteIsMac: false)
    }

    @Test func expiresIdleFlows() {
        var table = FlowTable()
        _ = table.insert(Flow(decision: .allowed, fromGuest: true, created: 0, lastSeen: 0), for: Self.key(1))
        var closed = Flow(decision: .allowed, fromGuest: true, created: 0, lastSeen: 0)
        closed.reset = true
        _ = table.insert(closed, for: Self.key(2))
        #expect(table.expire(at: 31 * 1_000_000_000, holdWait: .max).map(\.0) == [Self.key(2)])
        #expect(table.expire(at: 3_601 * 1_000_000_000, holdWait: .max).map(\.0) == [Self.key(1)])
    }

    @Test func keepsTheLimitEvictingClosedFlowsFirst() {
        var table = FlowTable()
        for port in 0..<FlowTable.limit {
            var flow = Flow(decision: .allowed, fromGuest: true, created: 0, lastSeen: 0)
            flow.reset = port == 7
            _ = table.insert(flow, for: Self.key(UInt16(port)))
        }
        let evicted = table.insert(
            Flow(decision: .allowed, fromGuest: true, created: 0, lastSeen: 0), for: Self.key(60000))
        #expect(evicted)
        #expect(table[Self.key(7)] == nil)
        let full = table.insert(
            Flow(decision: .allowed, fromGuest: true, created: 0, lastSeen: 0), for: Self.key(60001))
        #expect(!full)
    }

    // Running totals of what holds keep, frames and bytes both, as flows come, change and go.
    @Test func keepsTheHoldBudget() {
        var table = FlowTable()
        var flow = Flow(decision: .held, fromGuest: true, created: 0, lastSeen: 0)
        var hold = TLSHold(start: 1, since: 0)
        [UInt8](repeating: 1, count: 100).withUnsafeBytes { _ = hold.take($0, at: 1, frame: $0) }
        flow.hold = hold
        _ = table.insert(flow, for: Self.key(1))
        #expect(table.holds.count == 1)
        #expect(table.holds.bytes == 200, "the bytes and the frame that carried them")
        flow.decision = .allowed
        table[Self.key(1)] = flow
        #expect(table.holds.count == 0 && table.holds.bytes == 0)
        flow.decision = .held
        _ = table.insert(flow, for: Self.key(2))
        _ = table.removeAll()
        #expect(table.holds.count == 0 && table.holds.bytes == 0)
    }
}
