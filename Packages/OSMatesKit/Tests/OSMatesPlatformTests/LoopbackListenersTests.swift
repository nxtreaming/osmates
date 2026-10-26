import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// The worker's sockets on the Mac's loopback, with real sockets on ports the test picks (ADR-0084).
@Suite(.serialized, .timeLimit(.minutes(1))) struct LoopbackListenersTests {
    let listeners = LoopbackListeners()

    // A port free on both 127.0.0.1 and ::1, for TCP and UDP.
    static func freePort() throws -> UInt16 {
        for _ in 0..<50 {
            let probe = try TestSocket(.ipv4, SOCK_STREAM)
            try probe.bind(0)
            let port = probe.localPort
            probe.close()
            let checks = [
                (LoopbackListeners.Family.ipv4, SOCK_STREAM), (.ipv6, SOCK_STREAM), (.ipv4, SOCK_DGRAM),
                (.ipv6, SOCK_DGRAM),
            ]
            let free = try checks.allSatisfy { family, type in
                let socket = try TestSocket(family, type)
                defer { socket.close() }
                return (try? socket.bind(port)) != nil
            }
            if free { return port }
        }
        throw POSIXError(.EADDRINUSE)
    }

    @Test func listensOnBothLoopbackAddresses() async throws {
        let port = try Self.freePort()
        let listener = try await listeners.listenForStreams(on: port, probing: true)
        defer { listener.stop() }
        var accepted = listener.connections.makeAsyncIterator()
        for family in [LoopbackListeners.Family.ipv4, .ipv6] {
            let client = try TestSocket(family, SOCK_STREAM)
            defer { client.close() }
            try client.connect(port)
            let stream = try #require(await accepted.next())
            #expect(stream.peer.isLoopback)
            #expect(stream.peer.address == (family == .ipv4 ? .ipv4(IPv4Address(0x7F00_0001)) : .ipv6(.loopback)))
            stream.close(reset: false)
        }
    }

    @Test func bothOrNeither() async throws {
        let port = try Self.freePort()
        let holder = try TestSocket(.ipv6, SOCK_STREAM)
        defer { holder.close() }
        try holder.bind(port)
        try holder.listen()
        await #expect(throws: LoopbackListenError.inUse(address: "[::1]:\(port)")) {
            _ = try await listeners.listenForStreams(on: port, probing: false)
        }
        // Nothing stayed on 127.0.0.1.
        let check = try TestSocket(.ipv4, SOCK_STREAM)
        defer { check.close() }
        try check.bind(port)
    }

    // A forward never takes the loopback clients of a Mac service already bound to every address.
    @Test func refusesAPortAListenerHoldsOnEveryAddress() async throws {
        let port = try Self.freePort()
        let service = try TestSocket(.ipv4, SOCK_STREAM, address: .any)
        defer { service.close() }
        service.reuseAddress()
        try service.bind(port)
        try service.listen()
        await #expect(throws: LoopbackListenError.inUse(address: "127.0.0.1:\(port)")) {
            _ = try await listeners.listenForStreams(on: port, probing: true)
        }
    }

    @Test func refusesAPortBoundButNotListening() async throws {
        let port = try Self.freePort()
        let bound = try TestSocket(.ipv4, SOCK_STREAM, address: .any)
        defer { bound.close() }
        try bound.bind(port)
        let started = ContinuousClock.now
        await #expect(throws: LoopbackListenError.inUse(address: "127.0.0.1:\(port)")) {
            _ = try await listeners.listenForStreams(on: port, probing: true)
        }
        #expect(ContinuousClock.now - started >= .milliseconds(900), "the probe waited for its second")
    }

    // A forward whose guest closes first leaves TIME_WAIT on the Mac; it binds again at once.
    @Test func rebindsOverTimeWait() async throws {
        let port = try Self.freePort()
        let first = try await listeners.listenForStreams(on: port, probing: true)
        var accepted = first.connections.makeAsyncIterator()
        let client = try TestSocket(.ipv4, SOCK_STREAM)
        try client.connect(port)
        let stream = try #require(await accepted.next())
        try await stream.write(Data("bye".utf8))
        await stream.finishWriting()
        #expect(client.readAll() == Data("bye".utf8))
        stream.close(reset: false)
        client.close()
        first.stop()
        try await Task.sleep(for: .milliseconds(100))
        let plain = try TestSocket(.ipv4, SOCK_STREAM)
        #expect(throws: POSIXError.self, "only TIME_WAIT holds the port") { try plain.bind(port) }
        plain.close()

        let again = try await listeners.listenForStreams(on: port, probing: true)
        defer { again.stop() }
        var next = again.connections.makeAsyncIterator()
        let second = try TestSocket(.ipv4, SOCK_STREAM)
        defer { second.close() }
        try second.connect(port)
        #expect(await next.next() != nil)
    }

    // The order ADR-0084 states: a Mac program that binds every address later still binds, and loopback clients reach
    // the forward.
    @Test func aLaterWildcardServiceLosesLoopbackClients() async throws {
        let port = try Self.freePort()
        let listener = try await listeners.listenForStreams(on: port, probing: true)
        defer { listener.stop() }
        let service = try TestSocket(.ipv4, SOCK_STREAM, address: .any)
        defer { service.close() }
        service.reuseAddress()
        try service.bind(port)
        try service.listen()
        var accepted = listener.connections.makeAsyncIterator()
        let client = try TestSocket(.ipv4, SOCK_STREAM)
        defer { client.close() }
        try client.connect(port)
        #expect(await accepted.next() != nil)
    }

    @Test func mapsEACCESToDenied() async throws {
        await #expect(throws: LoopbackListenError.denied(address: "127.0.0.1:80")) {
            _ = try await listeners.listenForStreams(on: 80, probing: true)
        }
    }

    @Test func streamsHalfClose() async throws {
        let port = try Self.freePort()
        let listener = try await listeners.listenForStreams(on: port, probing: true)
        defer { listener.stop() }
        var accepted = listener.connections.makeAsyncIterator()
        let client = try TestSocket(.ipv6, SOCK_STREAM)
        defer { client.close() }
        try client.connect(port)
        let stream = try #require(await accepted.next())
        try client.write(Data("up".utf8))
        client.shutdownWrite()
        #expect(try await stream.read(upTo: 100) == Data("up".utf8))
        #expect(try await stream.read(upTo: 100) == nil)
        try await stream.write(Data("down".utf8))
        await stream.finishWriting()
        #expect(client.readAll() == Data("down".utf8))
        stream.close(reset: false)
    }

    @Test func resetSendsRST() async throws {
        let port = try Self.freePort()
        let listener = try await listeners.listenForStreams(on: port, probing: true)
        defer { listener.stop() }
        var accepted = listener.connections.makeAsyncIterator()
        let client = try TestSocket(.ipv4, SOCK_STREAM)
        defer { client.close() }
        try client.connect(port)
        let stream = try #require(await accepted.next())
        stream.close(reset: true)
        #expect(client.readError() == ECONNRESET)
    }

    @Test func datagramsCarryTheirPeer() async throws {
        let port = try Self.freePort()
        let listener = try await listeners.listenForDatagrams(on: port)
        defer { listener.stop() }
        var received = listener.datagrams.makeAsyncIterator()
        let one = try TestSocket(.ipv4, SOCK_DGRAM)
        let two = try TestSocket(.ipv6, SOCK_DGRAM)
        defer {
            one.close()
            two.close()
        }
        try one.send(Data("one".utf8), to: port)
        try two.send(Data("two".utf8), to: port)
        for _ in 0..<2 {
            let datagram = try #require(await received.next())
            #expect(datagram.peer.isLoopback)
            try await listener.send(datagram.data + Data("!".utf8), to: datagram.peer)
        }
        #expect(one.receive() == Data("one!".utf8))
        #expect(two.receive() == Data("two!".utf8))
    }

    @Test func udpCarries65507Bytes() async throws {
        let port = try Self.freePort()
        let listener = try await listeners.listenForDatagrams(on: port)
        defer { listener.stop() }
        var received = listener.datagrams.makeAsyncIterator()
        let client = try TestSocket(.ipv4, SOCK_DGRAM)
        defer { client.close() }
        client.setSendBuffer(65_535)
        let datagram = Data(repeating: 7, count: 65_507)
        try client.send(datagram, to: port)
        #expect(await received.next()?.data == datagram)
    }

    @Test func aSocketPairCarriesBytesBothWays() async throws {
        let (local, remote) = try SocketPairs.make()
        var status = stat()
        #expect(fstat(remote.fileDescriptor, &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK)
        try remote.write(contentsOf: Data("to the worker".utf8))
        #expect(try await local.read(upTo: 100) == Data("to the worker".utf8))
        try await local.write(Data("to the client".utf8))
        await local.finishWriting()
        #expect(try remote.readToEnd() == Data("to the client".utf8))
        local.close(reset: false)
    }
}

// A plain BSD socket on the Mac's loopback, or on every address, as clients and other programs use.
final class TestSocket {
    enum Address { case loopback, any }

    let family: LoopbackListeners.Family
    let address: Address
    private(set) var descriptor: Int32

    init(_ family: LoopbackListeners.Family, _ type: Int32, address: Address = .loopback) throws {
        self.family = family
        self.address = address
        descriptor = Darwin.socket(family.domain, type, 0)
        guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        if family == .ipv6 {
            setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit {
        close()
    }

    func close() {
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    private func withAddress<Result>(_ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        switch (family, address) {
        case (_, .loopback):
            return LoopbackListeners.withSocketAddress(family, port, body)
        case (.ipv4, .any):
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case (.ipv6, .any):
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
    }

    func reuseAddress() {
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    func setSendBuffer(_ size: Int32) {
        var size = size
        setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    func bind(_ port: UInt16) throws {
        guard withAddress(port, { Darwin.bind(descriptor, $0, $1) }) == 0 else { throw POSIXError.current }
    }

    func listen() throws {
        guard Darwin.listen(descriptor, 16) == 0 else { throw POSIXError.current }
    }

    func connect(_ port: UInt16) throws {
        guard withAddress(port, { Darwin.connect(descriptor, $0, $1) }) == 0 else { throw POSIXError.current }
    }

    var localPort: UInt16 {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return Sockets.peer(of: storage)?.port ?? 0
    }

    func write(_ data: Data) throws {
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count else { throw POSIXError.current }
    }

    func shutdownWrite() {
        Darwin.shutdown(descriptor, SHUT_WR)
    }

    func readAll() -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count > 0 else { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    // The error a read ends with, 0 for an end of file.
    func readError() -> Int32 {
        var buffer = [UInt8](repeating: 0, count: 16)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 { return errno }
            if count == 0 { return 0 }
        }
    }

    func send(_ data: Data, to port: UInt16) throws {
        let sent = withAddress(port) { address, length in
            data.withUnsafeBytes { sendto(descriptor, $0.baseAddress, $0.count, 0, address, length) }
        }
        guard sent == data.count else { throw POSIXError.current }
    }

    func receive() -> Data? {
        var buffer = [UInt8](repeating: 0, count: 70_000)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        return count < 0 ? nil : Data(buffer.prefix(count))
    }
}
