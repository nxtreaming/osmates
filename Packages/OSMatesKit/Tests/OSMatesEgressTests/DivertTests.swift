import Foundation
import Network
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesEgress

// TCP on loopback, where a test plays the guest, the Mac's listener and the server the guest asked for.
final class Loopback: @unchecked Sendable {
    let listener: NWListener
    let queue = DispatchQueue(label: "com.osmates.tests.loopback")
    private let lock = NSLock()
    private var taken: [NWConnection] = []

    // `starts`: the test reads what it takes; otherwise the code under test starts each connection itself.
    init(starts: Bool = true) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            lock.withLock { taken.append(connection) }
            if starts { connection.start(queue: queue) }
        }
    }

    var accepted: [NWConnection] {
        lock.withLock { taken }
    }

    func start() async throws -> UInt16 {
        listener.start(queue: queue)
        for _ in 0..<500 {
            if let port = listener.port?.rawValue, port != 0 { return port }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure(description: "the loopback listener did not start")
    }

    func stop() {
        listener.cancel()
        for connection in accepted { connection.cancel() }
    }

    static func connect(to port: UInt16, from local: UInt16? = nil) -> NWConnection {
        let parameters = NWParameters.tcp
        if let local, let localPort = NWEndpoint.Port(rawValue: local) {
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: localPort)
            parameters.allowLocalEndpointReuse = true
        }
        let connection = NWConnection(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any, using: parameters)
        connection.start(queue: DispatchQueue(label: "com.osmates.tests.client"))
        return connection
    }

    struct Read: Sendable {
        var data: Data?
        // The connection ended or failed.
        var ended: Bool
        var error: NWError?
    }

    // One read of at most `maximum` bytes. Network never ends a read that nothing answers, and a time limit's cancel
    // does not reach it, so past `limit` or at the test's cancel the read records an issue and cancels the connection.
    static func read(_ connection: NWConnection, maximum: Int, limit: Duration = .seconds(10)) async -> Read? {
        do {
            return try await withDeadline(limit) {
                await withCheckedContinuation { done in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, complete, error in
                        done.resume(returning: Read(data: data, ended: complete || error != nil, error: error))
                    }
                }
            }
        } catch {
            connection.cancel()
            Issue.record("Nothing came on the connection within \(limit): \(error)")
            return nil
        }
    }

    // What arrives until `count` bytes or the end; the end comes as nil data with the connection ended or failed.
    static func receive(_ connection: NWConnection, count: Int) async -> (bytes: [UInt8], ended: Bool) {
        var bytes: [UInt8] = []
        while bytes.count < count {
            guard let read = await read(connection, maximum: 65536) else { return (bytes, false) }
            bytes += read.data.map(Array.init) ?? []
            if read.ended { return (bytes, true) }
        }
        return (bytes, false)
    }

    static func send(_ text: String, on connection: NWConnection) {
        connection.send(content: Data(text.utf8), completion: .idempotent)
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }
}

// The HTTP relay on a diverted port-80 connection: the server's connection opens only once the first request passes,
// the request reaches it as sent, a request for another name resets both sides (ADR-0086 decision 11), a server
// that does not read holds the guest back, and the relay ends once both sides closed, the response whole, or at once
// when the run ends.
@Suite(.serialized, .timeLimit(.minutes(1))) struct HTTPRelayTests {
    static let request = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n"

    @Test func opensTheServersConnectionOnlyAfterTheFirstRequestPasses() async throws {
        let (guest, server, client, relay) = try await Self.relay()
        defer {
            guest.stop()
            server.stop()
            client.cancel()
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.accepted.isEmpty, "nothing reaches the server before a request")
        Loopback.send(Self.request, on: client)
        let upstream = try await Self.first(of: server)
        let received = await Loopback.receive(upstream, count: Self.request.utf8.count)
        #expect(String(decoding: received.bytes, as: UTF8.self) == Self.request)
        _ = relay
    }

    @Test func resetsBothSidesOnASecondHost() async throws {
        let (guest, server, client, relay) = try await Self.relay()
        defer {
            guest.stop()
            server.stop()
            client.cancel()
        }
        Loopback.send(Self.request, on: client)
        let upstream = try await Self.first(of: server)
        _ = await Loopback.receive(upstream, count: Self.request.utf8.count)
        Loopback.send("GET / HTTP/1.1\r\nHost: example.org\r\n\r\n", on: client)
        #expect(await Loopback.receive(client, count: 1).ended, "the guest's connection ends")
        #expect(await Loopback.receive(upstream, count: 1).ended, "the server's connection ends")
        _ = relay
    }

    // Its listener drops the relay on its end, so a finished exchange leaves no connection behind.
    @Test func endsOnceBothSidesClosed() async throws {
        let ended = Locked(false)
        let (guest, server, client, relay) = try await Self.relay { _ in ended.set(true) }
        defer {
            guest.stop()
            server.stop()
            client.cancel()
        }
        Loopback.send(Self.request, on: client)
        let upstream = try await Self.first(of: server)
        _ = await Loopback.receive(upstream, count: Self.request.utf8.count)
        let response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
        Loopback.send(response, on: upstream)
        upstream.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)

        let answer = await Loopback.receive(client, count: response.utf8.count + 1)
        #expect(String(decoding: answer.bytes, as: UTF8.self) == response && answer.ended)
        #expect(!ended.value, "the guest still sends")
        client.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        #expect(await Loopback.receive(upstream, count: 1).ended, "the server sees the guest's close")
        try await eventually("the relay ended", timeout: .seconds(3)) { ended.value }
        _ = relay
    }

    // The filter's stop cancels the relays its listeners took: both sides end at once.
    @Test func aCancelEndsBothSides() async throws {
        let ended = Locked(false)
        let (guest, server, client, relay) = try await Self.relay { _ in ended.set(true) }
        defer {
            guest.stop()
            server.stop()
            client.cancel()
        }
        Loopback.send(Self.request, on: client)
        let upstream = try await Self.first(of: server)
        _ = await Loopback.receive(upstream, count: Self.request.utf8.count)
        guest.queue.async { relay.0.cancel() }
        #expect(await Loopback.receive(client, count: 1).ended, "the guest's connection ends")
        #expect(await Loopback.receive(upstream, count: 1).ended, "the server's connection ends")
        try await eventually("the relay ended", timeout: .seconds(3)) { ended.value }
    }

    // A server's connection closed both ways fails while the end of its response still waits to be read: a guest
    // that closed its side first gets all of it.
    @Test func aGuestThatClosesFirstGetsTheWholeResponse() async throws {
        let ended = Locked(false)
        let (guest, server, client, relay) = try await Self.relay { _ in ended.set(true) }
        defer {
            guest.stop()
            server.stop()
            client.cancel()
        }
        Loopback.send(Self.request, on: client)
        client.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        let upstream = try await Self.first(of: server)
        #expect(await Loopback.receive(upstream, count: Self.request.utf8.count + 1).ended, "the guest's close")
        let size = 8 << 20
        let head = "HTTP/1.0 200 OK\r\nContent-Length: \(size)\r\n\r\n"
        Loopback.send(head, on: upstream)
        upstream.send(content: Data(repeating: 0x61, count: size), completion: .idempotent)
        upstream.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)

        let answer = await Loopback.receive(client, count: head.utf8.count + size + 1)
        #expect(answer.bytes.count == head.utf8.count + size && answer.ended)
        try await eventually("the relay ended", timeout: .seconds(3)) { ended.value }
        _ = relay
    }

    // The guest's connection was taken before the server's opened, so a server that refuses resets it. A port bound
    // without a listener drops the SYN on macOS; a closed one refuses it.
    @Test func aServerThatRefusesResetsTheGuest() async throws {
        let ended = Locked(false)
        let refusing = try Self.socket()
        close(refusing.socket)
        let guest = try Loopback(starts: false)
        defer { guest.stop() }
        let client = Loopback.connect(to: try await guest.start())
        defer { client.cancel() }
        let relay = try await Self.relay(on: guest, to: refusing.port) { _ in ended.set(true) }

        Loopback.send(Self.request, on: client)
        let read = await Loopback.read(client, maximum: 1)

        #expect(read?.error == .posix(.ECONNRESET), "reset, not a clean end")
        try await eventually("the relay ended", timeout: .seconds(3)) { ended.value }
        _ = relay
    }

    // The relay holds at most one read each way, so the guest's 256 MiB stop once the sockets between it and a server
    // that never reads are full, a few MiB on loopback, instead of piling up in the worker.
    @Test func readsTheGuestNoFasterThanTheServerTakes() async throws {
        let server = try Self.socket()
        defer { close(server.socket) }
        guard listen(server.socket, 1) == 0 else { throw Loopback.Failure(description: "listen: \(errno)") }
        let guest = try Loopback(starts: false)
        defer { guest.stop() }
        let guestPort = try await guest.start()
        let client = try Self.socket(connectingTo: guestPort)
        defer { close(client.socket) }
        let relay = try await Self.relay(on: guest, to: server.port)
        let size = 256 << 20
        let head = "PUT / HTTP/1.1\r\nHost: example.com\r\nContent-Length: \(size)\r\n\r\n"
        _ = head.withCString { send(client.socket, $0, strlen($0), 0) }
        var on: Int32 = 1
        setsockopt(client.socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(client.socket, F_SETFL, fcntl(client.socket, F_GETFL) | O_NONBLOCK)
        let chunk = [UInt8](repeating: 0x61, count: 1 << 20)
        var sent = 0
        let until = ContinuousClock.now + .seconds(3)
        while sent < size, ContinuousClock.now < until {
            let count = chunk.withUnsafeBytes { send(client.socket, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                sent += count
            } else {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(sent < 64 << 20, "the guest sent \(sent >> 20) MiB to a server that reads nothing")
        _ = fcntl(server.socket, F_SETFL, fcntl(server.socket, F_GETFL) | O_NONBLOCK)
        let upstream = accept(server.socket, nil, nil)
        defer { if upstream >= 0 { close(upstream) } }
        var first = [UInt8](repeating: 0, count: 14)
        let read = upstream >= 0 ? first.withUnsafeMutableBytes { recv(upstream, $0.baseAddress, $0.count, 0) } : -1
        #expect(read == 14 && first == Array("PUT / HTTP/1.1".utf8), "the request reached the server")
        _ = relay
    }

    // A TCP socket on 127.0.0.1 with its port, bound for listening or connected to `port`.
    static func socket(connectingTo port: UInt16? = nil) throws -> (socket: Int32, port: UInt16) {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Loopback.Failure(description: "socket") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = (port ?? 0).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let done = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                port == nil
                    ? bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0
                    : connect(socket, $0, length) == 0
            }
        }
        guard done else {
            close(socket)
            throw Loopback.Failure(description: "bind or connect: \(errno)")
        }
        return (socket, UInt16(bigEndian: address.sin_port))
    }

    // The relay between a guest connection on loopback and a server on loopback, which a range rule lets the guest
    // reach privately and the resolver names example.com.
    static func relay(ended: @escaping @Sendable (ObjectIdentifier) -> Void = { _ in }) async throws
        -> (Loopback, Loopback, NWConnection, (HTTPRelay, EgressFilter))
    {
        let server = try Loopback()
        let serverPort = try await server.start()
        let guest = try Loopback(starts: false)
        let guestPort = try await guest.start()
        let client = Loopback.connect(to: guestPort)
        return (guest, server, client, try await relay(on: guest, to: serverPort, ended: ended))
    }

    // The relay of the first connection `guest` takes, which calls `ended` as it calls its listener's. The filter goes
    // with the relay, which holds it weakly as a worker's listeners do.
    static func relay(
        on guest: Loopback, to serverPort: UInt16, ended: @escaping @Sendable (ObjectIdentifier) -> Void = { _ in }
    ) async throws -> (HTTPRelay, EgressFilter) {
        let resolver = FakeResolver()
        resolver.set(
            "example.com", .records([ResolvedRecord(name: "example.com", type: 1, ttl: 60, data: [127, 0, 0, 1])]))
        let filter = EgressFilter(
            machine: VirtualMachineID(), resolver: resolver, routeMTU: FakeHostRouteMTU(), listens: false)
        filter.apply(
            EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com"), try EgressRule("0.0.0.0/0")]))
        // A lookup never binds loopback (ADR-0153), so the test binds the name it serves on loopback itself.
        let name = try DomainName("example.com")
        filter.state.withLock { $0.names.bind(name, to: [.v4(0x7F00_0001)], at: DispatchTime.now().uptimeNanoseconds) }
        let accepted = try await first(of: guest)
        let relay = HTTPRelay(
            connection: accepted,
            entry: DivertEntry(
                remote: .v4(0x7F00_0001), remotePort: serverPort, kind: .http, rule: "example.com", name: nil,
                remoteIsMac: false),
            guest: .v4(0x7F00_0001), guestPort: 40000, filter: filter, connector: .admitting, ended: ended)
        relay.start(on: guest.queue)
        return (relay, filter)
    }

    static func first(of loopback: Loopback) async throws -> NWConnection {
        for _ in 0..<300 {
            if let connection = loopback.accepted.first { return connection }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Loopback.Failure(description: "no connection came")
    }
}

// The listeners a filter's diverts reach: a connection the filter did not divert is cancelled, and one it diverted
// for DNS over TCP is answered on it until the filter stops (ADR-0086 decision 7).
@Suite(.serialized, .timeLimit(.minutes(1))) struct DivertTests {
    @Test func takesOnlyTheConnectionsItDiverted() async throws {
        let filter = EgressFilter(
            machine: VirtualMachineID(), resolver: FakeResolver(), routeMTU: FakeHostRouteMTU(),
            clock: { DispatchTime.now().uptimeNanoseconds },
            limits: EgressFilter.Limits(),
            makeListeners: { filter, _, generation in
                // The real listener uses localhost; the simulated gateway has a separate address.
                DivertListeners(filter: filter, network: Self.loopback, generation: generation)
            })
        filter.apply(EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com")]))
        let network = EgressFilter.Network(
            guestMAC: TestFrames.fixture(MACAddress("02:00:00:00:00:05")), gateway: IPv4Address("127.0.0.2"),
            subnet: IPv4Subnet("127.0.0.0/8"), hostRead: HostAddressRead(sequence: 1, interfaces: []))
        let link = FakeLink()
        let made = filter.port(network: network, upstream: link.link)
        made.activate()
        defer { filter.stop() }
        var listening: UInt16?
        try await eventually("the listener started") {
            listening = filter.state.withLock { $0.listenerPorts[false] }
            return listening != nil
        }
        let port = try #require(listening, "the listener started")

        let stranger = Loopback.connect(to: port)
        defer { stranger.cancel() }
        #expect(await Loopback.receive(stranger, count: 1).ended, "not diverted: cancelled")

        // The guest's SYN for DNS over TCP, from the lease the Mac's DHCP reply gave, diverted to the listener.
        let lease: UInt32 = 0x7F00_0001
        let guestPort = UInt16.random(in: 40000...60000)
        let request = TestFrames.dhcpRequest(from: .v4(0), to: .v4(0xFFFF_FFFF), destinationMAC: .broadcast)
        request.withUnsafeBytes { made.link.write([$0]) }
        try #require(link.frames == [request], "the DHCP request reached the network")
        let ack = TestFrames.dhcp(type: 5, address: lease, from: .v4(0x7F00_0002))
        _ = ack.withUnsafeBytes { bytes in
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 2048, alignment: 1)
            defer { buffer.deallocate() }
            buffer.copyMemory(from: bytes)
            return filter.fromNetwork([buffer], lengths: [bytes.count], generation: filter.generation)
        }
        try #require(filter.state.withLock { $0.guardian?.lease } == lease, "the matching ACK granted the lease")
        link.clear()
        let syn = TestFrames.tcp(
            from: .v4(lease), to: TestFrames.address("8.8.8.8"),
            TestFrames.TCP(sourcePort: guestPort, destinationPort: 53, flags: [.syn]))
        syn.withUnsafeBytes { made.link.write([$0]) }
        try #require(link.frames.count == 1, "one diverted SYN reached the network")
        try #require(link.frames.first.flatMap(TestFrames.parsed)?.tcp?.destinationPort == port, "diverted")

        let query = TestFrames.query("example.org")
        let socket = try await LoopbackPeer.connected(to: port, from: guestPort)
        let answer = try await Self.exchange(on: socket, sending: [0, UInt8(query.count)] + query)
        let message = try DNSMessage.parse(Array(answer.dropFirst(2)))
        #expect(message.responseCode == 3, "the refused name's NXDOMAIN, answered on the diverted connection")

        // The run's end closes the connection the listener took, well before its 10 s idle end.
        filter.stop()
        do {
            let read = try await socket.read(upTo: 1)
            #expect(read.isEmpty, "read \(read.count) bytes")
        } catch let error as POSIXError {
            #expect(error.code == .ECONNRESET, "\(error)")
        }
    }

    static let loopback = EgressFilter.Network(
        guestMAC: TestFrames.fixture(MACAddress("02:00:00:00:00:05")), gateway: IPv4Address("127.0.0.1"),
        subnet: IPv4Subnet("127.0.0.0/8"), hostRead: HostAddressRead(sequence: 1, interfaces: []))

    // Real listeners on loopback, each kept for the test; `making` runs as they are made.
    static func listening(making: @escaping @Sendable (EgressFilter) -> Void = { _ in })
        -> (EgressFilter, Locked<[DivertListeners]>)
    {
        let made = Locked<[DivertListeners]>([])
        let filter = EgressFilter(
            machine: VirtualMachineID(), resolver: FakeResolver(), routeMTU: FakeHostRouteMTU(),
            clock: { DispatchTime.now().uptimeNanoseconds },
            limits: EgressFilter.Limits(),
            makeListeners: { filter, network, generation in
                let listeners = DivertListeners(filter: filter, network: network, generation: generation)
                if let listeners { made.set(made.value + [listeners]) }
                making(filter)
                return listeners
            })
        return (filter, made)
    }

    // As a join that waited past the run's end activates its port.
    @Test func aStoppedFilterTakesNoPort() {
        let (filter, made) = Self.listening()
        let link = FakeLink()
        let port = filter.port(network: Self.loopback, upstream: link.link)
        filter.stop()
        port.activate()
        let listening = filter.listeners.withLock { $0.current != nil }
        #expect(made.value.isEmpty)
        #expect(!listening)
        let syn = TestFrames.tcp(
            from: .v4(0x7F00_0001), to: TestFrames.address("8.8.8.8"), TestFrames.TCP(destinationPort: 53))
        syn.withUnsafeBytes { port.link.write([$0]) }
        #expect(link.frames.isEmpty)
    }

    // The run ends while an activation makes its listeners.
    @Test func listenersMadeWhileTheFilterStopsClose() {
        let (filter, made) = Self.listening { $0.stop() }
        let port = filter.port(network: Self.loopback, upstream: FakeLink().link)
        port.activate()
        #expect(made.value.count == 1)
        let listening = filter.listeners.withLock { $0.current != nil }
        #expect(made.value.allSatisfy { $0.isStopped })
        #expect(!listening)
    }

    // A message and its framed answer on a connection.
    static func exchange(on socket: LoopbackPeer, sending bytes: [UInt8]) async throws -> [UInt8] {
        try await socket.write(Data(bytes))
        var answer: [UInt8] = []
        while answer.count < 2 || answer.count < 2 + (Int(answer[0]) << 8 | Int(answer[1])) {
            let read = try await socket.read(upTo: 4096)
            guard !read.isEmpty else { break }
            answer += read
        }
        return answer
    }
}
