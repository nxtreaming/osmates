import Foundation
import Network
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesEgress

// The filter hands a granted host's TLS flows to osmatesd's listener, admitted by their source port, and serves the
// authority's revocation list on the gateway's revocation port while the machine has credential routes (ADR-0160
// points 5, 6).
@Suite(.serialized, .timeLimit(.minutes(1))) struct CredentialDivertTests {
    static let api = CredentialHost(name: "api.example.com")
    static let routes = CredentialRoutes(
        port: 49_200, hosts: [api, CredentialHost(name: "git.example.com", port: 8443)], authority: Data([1]),
        revocationList: Data("the list".utf8))
    static let apiAddress = TestFrames.address("93.184.215.14")
    static let allowlist = EgressPolicy(
        mode: .allowlist, rules: [try! EgressRule("api.example.com"), try! EgressRule("git.example.com:8443")])

    func rig(routes: CredentialRoutes? = routes, policy: EgressPolicy = allowlist) throws -> FilterRig {
        let rig = FilterRig(policy: policy)
        rig.lease()
        let name = try DomainName("api.example.com")
        rig.filter.state.withLock { $0.names.bind(name, to: [Self.apiAddress], at: rig.clock.now) }
        rig.filter.setCredentialRoutes(routes, admit: { _, _ in })
        return rig
    }

    func syn(to address: HostAddress, port: UInt16, from guestPort: UInt16 = 40_000) -> [UInt8] {
        TestFrames.tcp(to: address, TestFrames.TCP(sourcePort: guestPort, destinationPort: port, flags: [.syn]))
    }

    func destinationPort(_ frames: [[UInt8]]) -> UInt16? {
        frames.first.flatMap(TestFrames.parsed)?.tcp?.destinationPort
    }

    // A QUIC Initial's first bytes, which the filter never reads.
    func datagram(to address: HostAddress, port: UInt16 = 443) -> [UInt8] {
        TestFrames.udp(
            from: address.isIPv6 ? TestFrames.guest6 : TestFrames.guest4, to: address, destinationPort: port,
            payload: [0xC3, 0, 0, 0, 1])
    }

    func refusedRecords(_ rig: FilterRig) async -> [EgressRecord] {
        rig.clock.advance(seconds: 1.5)
        var records: [EgressRecord] = []
        for await batch in rig.filter.records {
            records += batch
            if records.contains(where: { $0.decision == .refused }) { break }
        }
        return records.filter { $0.decision == .refused }
    }

    @Test func divertsAFlowToAGrantedHostsAddressAndPort() throws {
        let rig = try rig()
        #expect(destinationPort(rig.send(syn(to: Self.apiAddress, port: 443))) == 47980)
        let entry = try #require(rig.filter.divertEntry(guest: TestFrames.guest4, port: 40_000))
        #expect(entry.kind == .credential)
        #expect(entry.remote == Self.apiAddress && entry.remotePort == 443)
        #expect(entry.name?.text == "api.example.com")
    }

    @Test func leavesOtherAddressesPortsAndRunsWithoutRoutesAsTheyWere() throws {
        let rig = try rig()
        let other = TestFrames.address("93.184.215.99")
        let name = try DomainName("api.example.com")
        rig.filter.state.withLock { $0.names.bind(name, to: [other], at: rig.clock.now) }
        // The same name on 8443 is no route of api.example.com, which is granted on 443.
        #expect(destinationPort(rig.send(syn(to: Self.apiAddress, port: 8443, from: 40_001))) != 47980)
        let without = try self.rig(routes: nil)
        #expect(destinationPort(without.send(syn(to: Self.apiAddress, port: 443))) == 443)
        #expect(without.filter.divertEntry(guest: TestFrames.guest4, port: 40_000) == nil)
    }

    @Test func aFlowThePolicyRefusesIsNotHandedOver() throws {
        let rig = try rig(policy: EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.org")]))
        #expect(rig.send(syn(to: Self.apiAddress, port: 443)).isEmpty)
        #expect(rig.filter.divertEntry(guest: TestFrames.guest4, port: 40_000) == nil)
    }

    // HTTP/3 would go past the proxy, so UDP to a granted host's address and port gets port unreachable in every mode,
    // a UDP rule's allowlist too, and the client goes to TCP.
    @Test(arguments: [EgressMode.open, .allowlist]) func refusesUDPToAGrantedHostWithPortUnreachable(mode: EgressMode)
        async throws
    {
        let rules = Self.allowlist.rules + [try EgressRule("udp api.example.com:443")]
        let rig = try rig(policy: mode == .open ? .open : EgressPolicy(mode: .allowlist, rules: rules))
        let apiAddress6 = TestFrames.address("2606:2800:21f:cb07:6820:80da:af6b:8b2c")
        let name = try DomainName("api.example.com")
        rig.filter.state.withLock { $0.names.bind(name, to: [apiAddress6], at: rig.clock.now) }
        for (address, code) in [(Self.apiAddress, UInt8(3)), (apiAddress6, 4)] {
            #expect(rig.send(datagram(to: address)).isEmpty, "\(address)")
            let reply = try #require(rig.fromNetwork().first.flatMap(TestFrames.parsed), "\(address)")
            #expect(reply.icmp?.type == (address.isIPv6 ? 1 : 3) && reply.icmp?.code == code, "\(address)")
            let guest = address.isIPv6 ? TestFrames.guest6 : TestFrames.guest4
            #expect(reply.ip?.source == address && reply.ip?.destination == guest, "\(address)")
        }
        let refused = await refusedRecords(rig)
        #expect(refused.map(\.transport) == ["udp", "udp"] && refused.allSatisfy { $0.reason == .credential })
        #expect(refused.allSatisfy { $0.port == 443 })
    }

    @Test func leavesUDPToOtherAddressesAndPortsAndRunsWithoutRoutes() throws {
        let rig = try rig(policy: .open)
        #expect(rig.send(datagram(to: TestFrames.address("93.184.215.99"))).count == 1)
        #expect(rig.send(datagram(to: Self.apiAddress, port: 8443)).count == 1)
        let without = try self.rig(routes: nil, policy: .open)
        #expect(without.send(datagram(to: Self.apiAddress)).count == 1)
    }

    // A datagram flow that began before the grant ends with it, and its next datagram is refused.
    @Test func newRoutesEndADatagramFlowToAGrantedHost() throws {
        let rig = try rig(routes: nil, policy: .open)
        #expect(rig.send(datagram(to: Self.apiAddress)).count == 1)
        rig.filter.setCredentialRoutes(Self.routes, admit: { _, _ in })
        #expect(rig.send(datagram(to: Self.apiAddress)).isEmpty)
        #expect(rig.fromNetwork().first.flatMap(TestFrames.parsed)?.icmp?.code == 3)
    }

    @Test func servesTheRevocationListOnTheGatewaysRevocationPortWhileThereAreRoutes() throws {
        let rig = try rig()
        let port = CredentialRoutes.revocationPort
        #expect(destinationPort(rig.send(syn(to: TestFrames.gateway4, port: port))) == 47980)
        #expect(rig.filter.divertEntry(guest: TestFrames.guest4, port: 40_000)?.kind == .revocation)
        let without = try self.rig(routes: nil)
        #expect(destinationPort(without.send(syn(to: TestFrames.gateway4, port: port))) != 47980)
    }

    @Test(arguments: [EgressMode.open, .allowlist]) func aGrantedHostGetsNoServiceBinding(mode: EgressMode) throws {
        let rig = try rig(policy: EgressPolicy(mode: mode, rules: mode == .open ? [] : Self.allowlist.rules))
        for name in ["api.example.com", "_8443._https.git.example.com"] {
            for type in [DNSMessage.RecordType.https, DNSMessage.RecordType.svcb] {
                let query = TestFrames.query(name, type: type)
                #expect(DNSForwarderTests.ask(rig, query).isEmpty, "\(name)")
                let answer = try #require(DNSForwarderTests.localAnswer(rig)?.0)
                #expect(answer.answers.isEmpty, "\(name)")
            }
        }
        if mode == .open {
            let other = TestFrames.query("example.org", type: DNSMessage.RecordType.https)
            #expect(DNSForwarderTests.ask(rig, other).count == 1)
        }
    }

    // A `host` rule for the Mac's port 80 keeps reaching the Mac while the machine has routes.
    @Test func leavesTheMacsPort80ToItsHostRule() throws {
        let policy = EgressPolicy(
            mode: .allowlist, rules: CredentialDivertTests.allowlist.rules + [try EgressRule("tcp host:80")])
        let rig = try rig(policy: policy)
        #expect(destinationPort(rig.send(syn(to: TestFrames.gateway4, port: 80))) == 80)
        #expect(rig.filter.divertEntry(guest: TestFrames.guest4, port: 40_000) == nil)
    }

    @Test func admitsThroughTheRoutesAdmission() async throws {
        let rig = try rig(routes: nil)
        #expect(await !rig.filter.admitCredential(sourcePort: 1, host: Self.api))
        let admitted = Mutex<[UInt16]>([])
        rig.filter.setCredentialRoutes(Self.routes, admit: { port, _ in admitted.withLock { $0.append(port) } })
        #expect(await rig.filter.admitCredential(sourcePort: 2, host: Self.api))
        rig.filter.setCredentialRoutes(Self.routes, admit: { _, _ in throw ServiceError.invalidInput("no") })
        #expect(await !rig.filter.admitCredential(sourcePort: 3, host: Self.api))
        #expect(admitted.withLock { $0 } == [2])
        rig.filter.stop()
        #expect(rig.filter.credentialRoutes == nil)
    }

    @Test func namesEachNetworksGateway() async throws {
        let filter = EgressFilter(
            machine: VirtualMachineID(), resolver: FakeResolver(), routeMTU: FakeHostRouteMTU(), listens: false)
        var gateways = filter.gateways.makeAsyncIterator()
        filter.port(network: TestFrames.network, upstream: FakeLink().link).activate()
        #expect(await gateways.next() == OSMatesDomain.IPAddress("192.168.65.1"))
        filter.stop()
        #expect(await gateways.next() == nil)
    }
}

@Suite struct ClientHelloBufferTests {
    static let routes = CredentialDivertTests.routes

    @Test func routesAHelloToAGrantedHostReadInPieces() {
        let hello = TestFrames.clientHello(serverName: "API.example.com.", recordSize: 40)
        for size in [1, 7, 100, hello.count] {
            var buffer = ClientHelloBuffer()
            var reading = ClientHelloBuffer.Reading.needMore
            var offset = 0
            while offset < hello.count, reading == .needMore {
                reading = buffer.take(hello[offset..<min(offset + size, hello.count)], port: 443, routes: Self.routes)
                offset += size
            }
            #expect(reading == .route(CredentialDivertTests.api), "\(size)")
        }
    }

    @Test func otherNamesPortsAndBytes() {
        var buffer = ClientHelloBuffer()
        #expect(
            buffer.take(TestFrames.clientHello(serverName: "api.example.com"), port: 8443, routes: Self.routes)
                == .other(serverName: "api.example.com"))
        buffer = ClientHelloBuffer()
        #expect(
            buffer.take(TestFrames.clientHello(serverName: "git.example.com"), port: 8443, routes: Self.routes)
                == .route(CredentialHost(name: "git.example.com", port: 8443)))
        buffer = ClientHelloBuffer()
        #expect(
            buffer.take(TestFrames.clientHello(serverName: nil), port: 443, routes: Self.routes)
                == .other(serverName: nil))
        buffer = ClientHelloBuffer()
        #expect(buffer.take(Array("GET / HTTP/1.1\r\n".utf8), port: 443, routes: Self.routes) == .notHello)
        buffer = ClientHelloBuffer()
        #expect(
            buffer.take(TestFrames.clientHello(serverName: "api.example.com"), port: 443, routes: nil)
                == .other(serverName: "api.example.com"))
    }

    @Test func holdsNoMoreThanSixteenKiB() {
        var buffer = ClientHelloBuffer()
        let start: [UInt8] = [22, 3, 1, 0x40, 0x00, 1, 0, 0x3F, 0xFC]
        #expect(buffer.take(start, port: 443, routes: Self.routes) == .needMore)
        let reading = buffer.take([UInt8](repeating: 0, count: 17 * 1024), port: 443, routes: Self.routes)
        #expect(reading == .notHello)
    }
}

@Suite struct RevocationResponderTests {
    static let list = Data("the list".utf8)

    func answer(_ text: String, list: Data? = list) -> String? {
        RevocationResponder.answer(to: Array(text.utf8), list: list).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func servesTheListAtItsPathAlone() throws {
        let served = try #require(answer("GET /osmates/authority.crl HTTP/1.1\r\nHost: 192.168.64.1\r\n\r\n"))
        #expect(served.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(served.contains("Content-Type: application/pkix-crl\r\n"))
        #expect(served.contains("Content-Length: 8\r\n"))
        #expect(served.hasSuffix("\r\n\r\nthe list"))
        let head = try #require(answer("HEAD /osmates/authority.crl HTTP/1.1\r\n\r\n"))
        #expect(head.hasSuffix("Connection: close\r\n\r\n"))
        #expect(answer("GET / HTTP/1.1\r\n\r\n")?.hasPrefix("HTTP/1.1 404") == true)
        #expect(answer("POST /osmates/authority.crl HTTP/1.1\r\n\r\n")?.hasPrefix("HTTP/1.1 404") == true)
        #expect(answer("GET /osmates/authority.crl HTTP/1.1\r\n\r\n", list: nil)?.hasPrefix("HTTP/1.1 404") == true)
        #expect(answer("GET /osmates/authority.crl HTTP/1.1\r\n") == nil)
    }
}

// The relay over loopback: the guest's connection, osmatesd's listener and the server another name reaches.
@Suite(.serialized, .timeLimit(.minutes(1))) struct CredentialRelayTests {
    static func relay(
        to listenerPort: UInt16, admit: @escaping CredentialAdmission, hello: [UInt8], entryName: DomainName? = nil,
        remotePort: UInt16 = 443
    ) async throws -> (Loopback, NWConnection, EgressFilter, CredentialRelay) {
        let guest = try Loopback(starts: false)
        let guestPort = try await guest.start()
        let client = Loopback.connect(to: guestPort)
        let filter = EgressFilter(
            machine: VirtualMachineID(), resolver: FakeResolver(), routeMTU: FakeHostRouteMTU(), listens: false)
        filter.apply(EgressPolicy(mode: .allowlist, rules: [try EgressRule("0.0.0.0/0")]))
        filter.setCredentialRoutes(
            CredentialRoutes(
                port: listenerPort, hosts: [CredentialDivertTests.api], authority: Data(), revocationList: Data()),
            admit: admit)
        let accepted = try await HTTPRelayTests.first(of: guest)
        let relay = CredentialRelay(
            connection: accepted,
            entry: DivertEntry(
                remote: .v4(0x7F00_0001), remotePort: remotePort, kind: .credential, rule: "0.0.0.0/0",
                name: entryName, remoteIsMac: false),
            guest: .v4(0x7F00_0001), guestPort: 40_000, filter: filter, connector: .admitting
        ) { _ in }
        relay.start(on: guest.queue)
        client.send(content: Data(hello), completion: .idempotent)
        return (guest, client, filter, relay)
    }

    @Test func handsAGrantedHostsHelloToOsmatesdOnceAdmitted() async throws {
        let osmatesd = try Loopback()
        let port = try await osmatesd.start()
        let admitted = Mutex<[(UInt16, CredentialHost)]>([])
        let hello = TestFrames.clientHello(serverName: "api.example.com")
        let (guest, client, filter, relay) = try await Self.relay(
            to: port, admit: { source, host in admitted.withLock { $0.append((source, host)) } }, hello: hello)
        defer {
            relay.cancel()
            guest.stop()
            osmatesd.stop()
            client.cancel()
            filter.stop()
        }
        let taken = try await HTTPRelayTests.first(of: osmatesd)
        let received = await Loopback.receive(taken, count: hello.count)
        #expect(received.bytes == hello)
        let source = admitted.withLock { $0.first }
        #expect(source?.1 == CredentialDivertTests.api)
        guard case .hostPort(_, let remote) = taken.endpoint else {
            Issue.record("no endpoint")
            return
        }
        #expect(source?.0 == remote.rawValue)
        Loopback.send("answer", on: taken)
        #expect(await Loopback.receive(client, count: 6).bytes == Array("answer".utf8))
    }

    @Test func aRefusedAdmissionResetsTheGuest() async throws {
        let osmatesd = try Loopback()
        let port = try await osmatesd.start()
        let (guest, client, filter, relay) = try await Self.relay(
            to: port, admit: { _, _ in throw ServiceError.invalidInput("no") },
            hello: TestFrames.clientHello(serverName: "api.example.com"))
        defer {
            relay.cancel()
            guest.stop()
            osmatesd.stop()
            filter.stop()
        }
        #expect(await Loopback.receive(client, count: 1).ended)
    }

    @Test func anotherNameGoesWhereTheGuestConnected() async throws {
        let server = try Loopback()
        let serverPort = try await server.start()
        let hello = TestFrames.clientHello(serverName: "example.org")
        let (guest, client, filter, relay) = try await Self.relay(
            to: 1, admit: { _, _ in Issue.record("no admission for another name") }, hello: hello,
            remotePort: serverPort)
        defer {
            relay.cancel()
            guest.stop()
            server.stop()
            client.cancel()
            filter.stop()
        }
        let taken = try await HTTPRelayTests.first(of: server)
        #expect(await Loopback.receive(taken, count: hello.count).bytes == hello)
    }
}
