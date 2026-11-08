import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesEgress

@Suite(.timeLimit(.minutes(1)))
struct DNSForwarderTests {
    static func rig(_ mode: EgressMode, _ rules: String...) -> FilterRig {
        let rig = FilterRig(policy: EgressPolicy(mode: mode, rules: rules.map { try! EgressRule($0) }))
        rig.lease()
        return rig
    }

    @discardableResult static func ask(_ rig: FilterRig, _ query: [UInt8], server: HostAddress = TestFrames.gateway4)
        -> [[UInt8]]
    {
        rig.send(TestFrames.udp(to: server, destinationPort: 53, payload: query))
    }

    // The forwarder's own answer, as the guest reads it.
    static func localAnswer(_ rig: FilterRig) -> (DNSMessage, ParsedFrame)? {
        for frame in rig.fromNetwork() {
            guard let parsed = TestFrames.parsed(frame), let ip = parsed.ip, parsed.udp?.sourcePort == 53 else {
                continue
            }
            let payload = Array(frame[ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)])
            if let message = try? DNSMessage.parse(payload) { return (message, parsed) }
        }
        return nil
    }

    static func reply(_ rig: FilterRig, to query: [UInt8], records: [DNSMessage.Record]) -> DNSMessage? {
        let frame = TestFrames.udp(
            from: TestFrames.gateway4, to: TestFrames.guest4, sourcePort: 53, destinationPort: 50000,
            payload: TestFrames.answer(to: query, records: records), sourceMAC: TestFrames.macMAC,
            destinationMAC: TestFrames.guestMAC)
        guard let back = rig.fromNetwork([frame]).first, let parsed = TestFrames.parsed(back), let ip = parsed.ip
        else { return nil }
        return try? DNSMessage.parse(Array(back[ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)]))
    }

    @Test(arguments: [false, true]) func aSilentProxyFinishesFallbackInsideReadinessBudget(failed: Bool) throws {
        var forwarder = DNSForwarder()
        let policy = CompiledPolicy(EgressPolicy(mode: .open))
        let query = TestFrames.query("", type: 2)
        let start: UInt64 = 1_000_000_000
        var records: [EgressRecord] = []
        let machine = VirtualMachineID()
        let action = forwarder.query(
            query, from: TestFrames.guest4, port: 50000, to: TestFrames.gateway4, gateway: TestFrames.gateway4,
            policy: policy, macs: (TestFrames.guestMAC, TestFrames.macMAC), now: start,
            records: &records, machine: machine)
        guard case .forward = action else {
            Issue.record("the query must first reach the proxy")
            return
        }
        #expect(forwarder.unanswered(at: start + DNSForwarder.upstreamWait - 1).isEmpty)
        let fallbackAt =
            start + DNSForwarder.upstreamWait
            + UInt64(DNSLookupBudget.tickInterval / .nanoseconds(1))
        let pending = try #require(forwarder.unanswered(at: fallbackAt).first)
        #expect(forwarder.resolving == 1)
        let completedAt = fallbackAt + UInt64(DNSLookupBudget.resolverWait / .nanoseconds(1))
        var names = NameMap()
        let bytes = DNSForwarder.answer(
            pending.1.query, from: failed ? .failed : .records([Self.rootServer]), policy: policy,
            hosts: CompiledHosts(TestFrames.network.hostAddresses), names: &names, now: completedAt,
            records: &records, machine: machine, limit: DNSMessage.maximumUDP)
        forwarder.endResolving()
        let reply = try DNSMessage.parse(bytes)
        #expect(reply.id == pending.0.id)
        #expect(reply.responseCode == (failed ? 2 : 0))
        #expect(forwarder.resolving == 0 && forwarder.pending.isEmpty)
        #expect(completedAt < start + UInt64(DNSLookupBudget.lookupTimeout / .nanoseconds(1)))
        #expect(DNSLookupBudget.lookupTimeout <= .seconds(10), "the agent's supported maximum")
        let server = IPv4Address(0xC0A8_4101)
        let route = HostRoute(interface: "en0", isTunnel: false)
        let readiness = GuestReadinessCheck.network(
            addresses: [GuestAddress(interface: "eth0", address: "192.168.65.2")], internet: route,
            servers: [server], targets: [server],
            check: NetworkCheck(
                probes: [NetworkProbe(target: "192.168.65.1:53", outcome: .connected)],
                lookups: [
                    NameLookup(
                        server: server.description, outcome: failed ? .failed : .answered,
                        rcode: Int(reply.responseCode))
                ]), route: { _ in route })
        if failed {
            guard case .noDNS = readiness else {
                Issue.record("unavailable DNS must fail readiness")
                return
            }
        } else {
            #expect(readiness == .connected)
        }
    }

    @Test func forwardsAWellFormedQueryWithTheEDNSClamp() throws {
        let rig = Self.rig(.allowlist, "example.com")
        let sent = Self.ask(rig, TestFrames.query("example.com", edns: 4096))
        let parsed = try #require(sent.first.flatMap(TestFrames.parsed))
        let ip = try #require(parsed.ip)
        let message = try DNSMessage.parse(Array(sent[0][ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)]))
        #expect(message.edns?.payloadSize == 1232)
        #expect(ip.destination == TestFrames.gateway4)
    }

    @Test(arguments: [true, false]) func answersRefusedNamesWithoutAnUpstreamQuery(edns: Bool) throws {
        let rig = Self.rig(.allowlist, "example.com")
        #expect(Self.ask(rig, TestFrames.query("example.org", edns: edns ? 1232 : nil)).isEmpty)
        let (answer, _) = try #require(Self.localAnswer(rig))
        #expect(answer.responseCode == 3)
        #expect(answer.authority.isEmpty)
        #expect(answer.edns?.extendedErrors == (edns ? [15] : nil))
        #expect(rig.resolver.queries.isEmpty)
    }

    @Test func answersNoDataWhenARuleLiesBelowTheName() throws {
        let rig = Self.rig(.allowlist, "api.example.com")
        #expect(Self.ask(rig, TestFrames.query("example.com")).isEmpty)
        let (answer, _) = try #require(Self.localAnswer(rig))
        #expect(answer.responseCode == 0)
        #expect(answer.answers.isEmpty)
    }

    @Test(arguments: [
        ("printer.local", UInt16(1), UInt8(3)), ("1.0.254.169.in-addr.arpa", 12, 3), ("_dns.resolver.arpa", 64, 0),
        ("localhost", 1, 0),
    ])
    func answersLocallyServedNames(name: String, type: UInt16, code: UInt8) throws {
        let rig = Self.rig(.open)
        #expect(Self.ask(rig, TestFrames.query(name, type: type)).isEmpty)
        let (answer, _) = try #require(Self.localAnswer(rig))
        #expect(answer.responseCode == code)
        if name == "localhost" {
            #expect(answer.answers.first?.data == [127, 0, 0, 1])
        }
    }

    // The agent's readiness probe asks the root's NS; a FORMERR here left filtered runs without a name service.
    @Test func sendsTheRootsQuestionOnWhenOpen() throws {
        let rig = Self.rig(.open)
        let query = TestFrames.query("", type: 2)
        let sent = Self.ask(rig, query)
        #expect(sent.count == 1)
        #expect(sent.first.flatMap(TestFrames.parsed)?.ip?.destination == TestFrames.gateway4)
        let answer = try #require(Self.reply(rig, to: query, records: []))
        #expect(answer.responseCode == 0)
        #expect(answer.questions.map(\.name) == [""])
        #expect(rig.resolver.queries.isEmpty)
    }

    @Test(arguments: [
        (EgressMode.allowlist, ["example.com"], UInt8(0)), (.allowlist, ["1.1.1.0/24"], 3), (.blocked, [], 3),
    ])
    func answersTheRootsQuestionByThePolicy(mode: EgressMode, rules: [String], code: UInt8) throws {
        let rig = FilterRig(policy: EgressPolicy(mode: mode, rules: try rules.map { try EgressRule($0) }))
        rig.lease()
        #expect(Self.ask(rig, TestFrames.query("", type: 2)).isEmpty)
        let (answer, _) = try #require(Self.localAnswer(rig))
        #expect(answer.responseCode == code)
        #expect(answer.answers.isEmpty)
        let streamed = Locked<DNSMessage?>(nil)
        rig.filter.answerStream(TestFrames.query("", type: 2)) { streamed.set(try? DNSMessage.parse($0)) }
        #expect(streamed.value?.responseCode == code && streamed.value?.answers.isEmpty == true, "over TCP")
        #expect(rig.resolver.queries.isEmpty)
    }

    // a.root-servers.net, as the Mac's resolver gives the root's NS record.
    static let rootServer = ResolvedRecord(
        name: "", type: 2, ttl: 518_400,
        data: [1] + Array("a".utf8) + [12] + Array("root-servers".utf8) + [3] + Array("net".utf8) + [0])

    // Over TCP, as after a truncated answer over UDP, the Mac's resolver answers the root as it answers a name.
    @Test func answersTheRootsQuestionOverTCPThroughTheResolver() throws {
        let rig = Self.rig(.open)
        rig.resolver.set(".", type: 2, .records([Self.rootServer]))
        let streamed = Locked<DNSMessage?>(nil)
        rig.filter.answerStream(TestFrames.query("", type: 2)) { streamed.set(try? DNSMessage.parse($0)) }
        let answer = try #require(streamed.value)
        #expect(answer.responseCode == 0)
        #expect(answer.answers.map(\.name) == [""] && answer.answers.first?.ttl == 300)
        #expect(answer.answers.first?.pieces == [.name("a.root-servers.net")])
        #expect(rig.resolver.queries == [". 2"])
    }

    // The proxy silent past its wait: the Mac's resolver answers the root's question over UDP too.
    @Test func answersTheRootsQuestionThroughTheMacsResolverWhenTheProxyIsSilent() async throws {
        let rig = Self.rig(.open)
        rig.resolver.set(".", type: 2, .records([Self.rootServer]))
        #expect(Self.ask(rig, TestFrames.query("", type: 2)).count == 1)
        rig.clock.advance(seconds: 1.25)
        var answered: DNSMessage?
        for _ in 0..<200 where answered == nil {
            try await Task.sleep(for: .milliseconds(10))
            answered = Self.localAnswer(rig)?.0
        }
        #expect(answered?.responseCode == 0)
        #expect(answered?.answers.first?.pieces == [.name("a.root-servers.net")])
        #expect(rig.resolver.queries == [". 2"])
    }

    // A policy that closed while the resolver was asked answers the root as it would now, and binds nothing.
    @Test(arguments: [(EgressMode.allowlist, ["example.com"], UInt8(0)), (.blocked, [], 3)])
    func answersTheRootFromTheResolverAsThePolicyNowSays(mode: EgressMode, rules: [String], code: UInt8) throws {
        let policy = CompiledPolicy(EgressPolicy(mode: mode, rules: try rules.map { try EgressRule($0) }))
        var names = NameMap()
        var records: [EgressRecord] = []
        let payload = DNSForwarder.answer(
            try DNSMessage.parse(TestFrames.query("", type: 2)), from: .records([Self.rootServer]), policy: policy,
            hosts: CompiledHosts(HostAddresses(TestFrames.hostInterfaces)), names: &names, now: 0,
            records: &records, machine: VirtualMachineID(), limit: 1232)
        let answer = try DNSMessage.parse(payload)
        #expect(answer.responseCode == code && answer.answers.isEmpty)
        #expect(records.map(\.decision) == [.refused] && records.first?.name == ".")
    }

    @Test func answersOtherOpcodesAndMalformedMessagesLocally() throws {
        let rig = Self.rig(.allowlist, "example.com")
        var notify = TestFrames.query("example.com")
        notify[2] = 0x20
        #expect(Self.ask(rig, notify).isEmpty)
        #expect(try #require(Self.localAnswer(rig)).0.responseCode == 4)
        #expect(Self.ask(rig, [0x12, 0x34, 0x01]).isEmpty)
        #expect(try #require(Self.localAnswer(rig)).0.id == 0x1234)
    }

    @Test func rewritesAnyServerToTheGatewayAndBackInAllowlist() throws {
        let rig = Self.rig(.allowlist, "example.com")
        let query = TestFrames.query("example.com")
        let sent = Self.ask(rig, query, server: TestFrames.address("1.1.1.1"))
        #expect(sent.first.flatMap(TestFrames.parsed)?.ip?.destination == TestFrames.gateway4)
        let frame = TestFrames.udp(
            from: TestFrames.gateway4, to: TestFrames.guest4, sourcePort: 53, destinationPort: 50000,
            payload: TestFrames.answer(to: query, records: [TestFrames.a("example.com", "93.184.215.14")]),
            sourceMAC: TestFrames.macMAC, destinationMAC: TestFrames.guestMAC)
        let back = try #require(rig.fromNetwork([frame]).first.flatMap(TestFrames.parsed))
        #expect(back.ip?.source == TestFrames.address("1.1.1.1"))
    }

    @Test func leavesOtherServersAloneWhenOpen() {
        let rig = Self.rig(.open)
        let sent = Self.ask(rig, TestFrames.query("example.com"), server: TestFrames.address("1.1.1.1"))
        #expect(sent.first.flatMap(TestFrames.parsed)?.ip?.destination == TestFrames.address("1.1.1.1"))
    }

    @Test func bindsAddressesToTheQuestionAndItsCNAMEChain() throws {
        let rig = Self.rig(.allowlist, "www.example.com")
        let query = TestFrames.query("www.example.com")
        Self.ask(rig, query)
        let answer = try #require(
            Self.reply(
                rig, to: query,
                records: [
                    TestFrames.cname("www.example.com", "edge.cdn.net"), TestFrames.a("edge.cdn.net", "93.184.215.14"),
                    TestFrames.a("other.net", "1.2.3.4"),
                ]))
        #expect(answer.answers.map(\.name) == ["www.example.com", "edge.cdn.net"])
        #expect(answer.answers.allSatisfy { $0.ttl <= 300 })
        #expect(rig.send(EgressFilterTests.tcpFrame(to: TestFrames.address("93.184.215.14"), port: 443)).count == 1)
        #expect(rig.send(EgressFilterTests.tcpFrame(to: TestFrames.address("1.2.3.4"), port: 443)).isEmpty)
    }

    @Test func stripsNonGlobalAddressesUnlessARuleAllows() async throws {
        let rig = Self.rig(.allowlist, "example.com", "10.1.0.0/16")
        let query = TestFrames.query("example.com", edns: 1232)
        Self.ask(rig, query)
        let answer = try #require(
            Self.reply(
                rig, to: query,
                records: [
                    TestFrames.a("example.com", "10.0.0.1"), TestFrames.a("example.com", "10.1.2.3"),
                    TestFrames.a("example.com", "93.184.215.14"),
                ]))
        let addresses = answer.answers.compactMap(DNSForwarder.address).map(\.description)
        #expect(addresses == ["10.1.2.3", "93.184.215.14"])
        #expect(answer.edns?.extendedErrors == [4])
        var records: [EgressRecord] = []
        for await batch in rig.filter.records {
            records += batch
            if records.contains(where: { $0.reason == .rebinding }) { break }
        }
        let refused = try #require(records.first { $0.reason == .rebinding })
        #expect(refused.decision == .refused && refused.name == "example.com" && refused.answers == ["10.0.0.1"])
        #expect(refused.allowingRule == nil, "a private address is not allowed with one click")
    }

    @Test func refusesRebindingAnswersFromTheMacsResolver() throws {
        let query = try DNSMessage.parse(TestFrames.query("example.com"))
        var names = NameMap()
        var records: [EgressRecord] = []
        let payload = DNSForwarder.answer(
            query,
            from: .records([
                ResolvedRecord(name: "example.com", type: 1, ttl: 60, data: [127, 0, 0, 1]),
                ResolvedRecord(name: "example.com", type: 1, ttl: 60, data: [93, 184, 215, 14]),
            ]),
            policy: CompiledPolicy(EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com")])),
            hosts: CompiledHosts(HostAddresses(TestFrames.hostInterfaces)), names: &names, now: 0, records: &records,
            machine: VirtualMachineID(), limit: 1232)
        let answer = try DNSMessage.parse(payload)
        #expect(answer.answers.compactMap(DNSForwarder.address).map(\.description) == ["93.184.215.14"])
        #expect(records.map(\.decision) == [.allowed, .refused])
        #expect(records.last?.reason == .rebinding && records.last?.answers == ["127.0.0.1"])
    }

    @Test func keepsPrivateAnswersWhenOpen() throws {
        let rig = Self.rig(.open)
        let query = TestFrames.query("intranet.example")
        Self.ask(rig, query)
        let answer = try #require(Self.reply(rig, to: query, records: [TestFrames.a("intranet.example", "10.0.0.1")]))
        #expect(answer.answers.count == 1)
    }

    @Test(arguments: [UInt16(64), 65]) func answersHTTPSAndSVCBEmpty(type: UInt16) throws {
        let rig = Self.rig(.allowlist, "example.com")
        #expect(Self.ask(rig, TestFrames.query("example.com", type: type)).isEmpty)
        let (answer, _) = try #require(Self.localAnswer(rig))
        #expect(answer.responseCode == 0)
        #expect(answer.answers.isEmpty)
    }

    @Test func limitsQueries() {
        let rig = Self.rig(.allowlist, "*.example.com")
        var forwarded = 0
        for index in 0..<(DNSForwarder.inFlightLimit + 5) {
            forwarded +=
                Self.ask(
                    rig, TestFrames.query("n\(index).example.com", id: UInt16(index))
                ).count
        }
        #expect(forwarded == DNSForwarder.inFlightLimit)
    }

    // The proxy serves IPv4 only: an IPv6 query goes to the Mac's resolver even when the Mac has an IPv6 address on
    // the network (ADR-0086 decision 12).
    @Test func answersIPv6QueriesThroughTheMacsResolver() async throws {
        let rig = Self.rig(.allowlist, "example.com")
        rig.resolver.set(
            "example.com",
            .records([ResolvedRecord(name: "example.com", type: 1, ttl: 60, data: [93, 184, 215, 14])]))
        let query = TestFrames.udp(
            from: TestFrames.guest6, to: TestFrames.gateway6, destinationPort: 53,
            payload: TestFrames.query("example.com"))
        #expect(rig.send(query).isEmpty, "not sent to [gateway]:53")
        var answered: (DNSMessage, ParsedFrame)?
        for _ in 0..<200 where answered == nil {
            try await Task.sleep(for: .milliseconds(10))
            answered = Self.localAnswer(rig)
        }
        #expect(answered?.0.answers.compactMap(DNSForwarder.address).map(\.description) == ["93.184.215.14"])
        #expect(answered?.1.ip?.source == TestFrames.gateway6)
        #expect(rig.resolver.queries == ["example.com 1"])
    }

    // The proxy writes names compressed (RFC 1035 4.1.4); its answer comes back edited and whole, its SOA's names
    // read through their pointers.
    @Test func editsCompressedAnswersWhole() throws {
        let rig = Self.rig(.allowlist, "example.com")
        let query = TestFrames.query("example.com", type: 28)
        Self.ask(rig, query)
        var reply = Array(query.prefix(4)) + [0, 1, 0, 0, 0, 1, 0, 0]
        reply[2] = 0x81
        reply[3] = 0x80
        reply += Array(query[12...])
        let mname: [UInt8] = [2] + Array("ns".utf8) + [5] + Array("icann".utf8) + [3] + Array("org".utf8) + [0]
        let icann = reply.count + 12 + 3
        let rname: [UInt8] = [3] + Array("noc".utf8) + [3] + Array("dns".utf8) + [0xC0, UInt8(icann)]
        let numbers = [UInt8](repeating: 1, count: 20)
        let data = mname + rname + numbers
        reply += [0xC0, 12, 0, 6, 0, 1, 0, 0, 0x0E, 0x10, UInt8(data.count >> 8), UInt8(data.count & 0xFF)] + data
        let frame = TestFrames.udp(
            from: TestFrames.gateway4, to: TestFrames.guest4, sourcePort: 53, destinationPort: 50000, payload: reply,
            sourceMAC: TestFrames.macMAC, destinationMAC: TestFrames.guestMAC)
        let back = try #require(rig.fromNetwork([frame]).first)
        let parsed = try #require(TestFrames.parsed(back))
        let ip = try #require(parsed.ip)
        let answer = try DNSMessage.parse(Array(back[ip.payloadOffset..<(ip.payloadOffset + ip.payloadLength)]))
        let soa = try #require(answer.authority.first)
        #expect(soa.name == "example.com" && soa.ttl == 300)
        #expect(soa.pieces == [.name("ns.icann.org"), .name("noc.dns.icann.org"), .bytes(numbers)])
        #expect(back.count <= frame.count)
    }

    @Test func marksDnssdAnswersReduced() async throws {
        let rig = Self.rig(.allowlist, "example.com")
        rig.resolver.set(
            "example.com",
            .records([ResolvedRecord(name: "example.com", type: 1, ttl: 900, data: [93, 184, 215, 14])]))
        Self.ask(rig, TestFrames.query("example.com"))
        rig.clock.advance(seconds: 1.25)
        var answered: DNSMessage?
        for _ in 0..<200 where answered == nil {
            try await Task.sleep(for: .milliseconds(10))
            answered = Self.localAnswer(rig)?.0
        }
        #expect(answered?.answers.first?.ttl == 300)
        var records: [EgressRecord] = []
        for await batch in rig.filter.records {
            records += batch
            if records.contains(where: { $0.rule == "reduced" }) { break }
        }
        #expect(records.contains { $0.type == .dns && $0.rule == "reduced" })
        #expect(rig.filter.status().upstreamSilent)
    }

    // Only a `host` rule keeps the Mac's address; loopback never (ADR-0153 point 17).
    @Test func keepsTheMacsAddressUnderAHostRule() async throws {
        let rig = Self.rig(.allowlist, "db.example", "tcp host:5432")
        let query = TestFrames.query("db.example")
        Self.ask(rig, query)
        let forwarded = try #require(
            Self.reply(
                rig, to: query,
                records: [TestFrames.a("db.example", "192.168.50.54"), TestFrames.a("db.example", "192.168.50.99")]))
        #expect(forwarded.answers.compactMap(DNSForwarder.address).map(\.description) == ["192.168.50.54"])

        let policy = CompiledPolicy(
            EgressPolicy(mode: .allowlist, rules: [try EgressRule("db.example"), try EgressRule("tcp host:5432")]))
        let hosts = CompiledHosts(HostAddresses(TestFrames.hostInterfaces))
        var names = NameMap()
        var records: [EgressRecord] = []
        let resolved: [ResolvedRecord] = [
            ResolvedRecord(name: "db.example", type: 1, ttl: 60, data: [192, 168, 50, 54]),
            ResolvedRecord(name: "db.example", type: 1, ttl: 60, data: [192, 168, 50, 99]),
            ResolvedRecord(name: "db.example", type: 1, ttl: 60, data: [127, 0, 0, 1]),
        ]
        let payload = DNSForwarder.answer(
            try DNSMessage.parse(query), from: .records(resolved), policy: policy, hosts: hosts, names: &names, now: 0,
            records: &records, machine: VirtualMachineID(), limit: 1232)
        #expect(
            try DNSMessage.parse(payload).answers.compactMap(DNSForwarder.address).map(\.description) == [
                "192.168.50.54"
            ])
        let own = DNSForwarder.addresses(
            of: try DomainName("db.example"), in: resolved, policy: policy, hosts: hosts)
        #expect(own.map(\.description) == ["192.168.50.54"], "the worker's own lookup")
        let wide = CompiledPolicy(EgressPolicy(mode: .allowlist, rules: [try EgressRule("0.0.0.0/0")]))
        #expect(!wide.keepsAnswer(.v4(0x7F00_0001), hosts: hosts), "loopback, whatever the ranges")
        #expect(wide.keepsAnswer(.v4(0xC0A8_3263), hosts: hosts), "another private address by a range")
        #expect(!wide.keepsAnswer(.v4(0xC0A8_3236), hosts: hosts), "the Mac's without a host rule")
        _ = await rig.stopAndCollect()
    }
}
