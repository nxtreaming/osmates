import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// BSD sockets: Network framework cannot hold both loopback addresses at one port in one process (ADR-0084).
public struct LoopbackListeners: LoopbackListening {
    static let probeTimeout = Duration.seconds(1)
    static let backlog: Int32 = 128
    static let udpSendBuffer: Int32 = 65_535
    static let udpReceiveBuffer: Int32 = 1 << 20

    public init() {}

    public func listenForStreams(on port: UInt16, probing: Bool) async throws(LoopbackListenError)
        -> any StreamListener
    {
        let descriptors = try await Self.offTheCaller { () throws(LoopbackListenError) in
            try Self.bindBoth(port, type: SOCK_STREAM, probing: probing)
        }
        return StreamSockets(descriptors: descriptors)
    }

    public func listenForDatagrams(on port: UInt16) async throws(LoopbackListenError) -> any DatagramListener {
        let descriptors = try await Self.offTheCaller { () throws(LoopbackListenError) in
            try Self.bindBoth(port, type: SOCK_DGRAM, probing: false)
        }
        return DatagramSockets(descriptors: descriptors)
    }

    // A probe waits up to a second, which the caller's thread does not.
    private static func offTheCaller(
        _ body: @escaping @Sendable () throws(LoopbackListenError) -> [Int32]
    ) async throws(LoopbackListenError) -> [Int32] {
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<[Int32], LoopbackListenError>, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { () throws(LoopbackListenError) in try body() })
            }
        }
        return try result.get()
    }

    enum Family {
        case ipv4
        case ipv6

        var domain: Int32 { self == .ipv4 ? AF_INET : AF_INET6 }

        func text(_ port: UInt16) -> String {
            self == .ipv4 ? "127.0.0.1:\(port)" : "[::1]:\(port)"
        }
    }

    static func bindBoth(_ port: UInt16, type: Int32, probing: Bool) throws(LoopbackListenError) -> [Int32] {
        let first = try bound(.ipv4, port: port, type: type, probing: probing)
        do {
            return [first, try bound(.ipv6, port: port, type: type, probing: probing)]
        } catch {
            Darwin.close(first)
            throw error
        }
    }

    // No SO_REUSEADDR on a first bind, so a forward never takes the clients of a Mac service bound to every address.
    static func bound(_ family: Family, port: UInt16, type: Int32, probing: Bool) throws(LoopbackListenError) -> Int32 {
        let address = family.text(port)
        let descriptor = try socket(family, type: type, address: address)
        if bind(descriptor, family, port) {
            return try listening(descriptor, type: type, address: address)
        }
        let error = errno
        Darwin.close(descriptor)
        guard error == EADDRINUSE, type == SOCK_STREAM, probing, refusesConnections(family, port: port) else {
            throw failure(error, address: address)
        }
        let reused = try socket(family, type: type, address: address)
        _ = Sockets.set(reused, SOL_SOCKET, SO_REUSEADDR, 1)
        guard bind(reused, family, port) else {
            let error = errno
            Darwin.close(reused)
            throw failure(error, address: address)
        }
        return try listening(reused, type: type, address: address)
    }

    private static func socket(_ family: Family, type: Int32, address: String) throws(LoopbackListenError) -> Int32 {
        let descriptor = Darwin.socket(family.domain, type, 0)
        guard descriptor >= 0 else { throw failure(errno, address: address) }
        Sockets.configure(descriptor)
        Sockets.setNonBlocking(descriptor)
        if family == .ipv6 {
            _ = Sockets.set(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, 1)
        }
        if type == SOCK_DGRAM {
            _ = Sockets.set(descriptor, SOL_SOCKET, SO_SNDBUF, udpSendBuffer)
            _ = Sockets.set(descriptor, SOL_SOCKET, SO_RCVBUF, udpReceiveBuffer)
        }
        return descriptor
    }

    private static func listening(_ descriptor: Int32, type: Int32, address: String) throws(LoopbackListenError)
        -> Int32
    {
        guard type == SOCK_STREAM else { return descriptor }
        guard Darwin.listen(descriptor, backlog) == 0 else {
            let error = errno
            Darwin.close(descriptor)
            throw failure(error, address: address)
        }
        return descriptor
    }

    static func bind(_ descriptor: Int32, _ family: Family, _ port: UInt16) -> Bool {
        withSocketAddress(family, port) { address, length in Darwin.bind(descriptor, address, length) == 0 }
    }

    static func withSocketAddress<Result>(
        _ family: Family, _ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result
    ) -> Result {
        switch family {
        case .ipv4:
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case .ipv6:
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            address.sin6_addr = in6addr_loopback
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
    }

    // Only a refusal means connections alone hold the port; a bound socket that does not listen lets it time out.
    static func refusesConnections(_ family: Family, port: UInt16) -> Bool {
        let descriptor = Darwin.socket(family.domain, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        Sockets.configure(descriptor)
        Sockets.setNonBlocking(descriptor)
        let started = withSocketAddress(family, port) { address, length in Darwin.connect(descriptor, address, length) }
        if started == 0 { return false }
        if errno == ECONNREFUSED { return true }
        guard errno == EINPROGRESS else { return false }
        var entry = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        let milliseconds = Int32(probeTimeout.components.seconds * 1000)
        guard poll(&entry, 1, milliseconds) > 0 else { return false }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { return false }
        return error == ECONNREFUSED
    }

    static func failure(_ error: Int32, address: String) -> LoopbackListenError {
        switch error {
        case EADDRINUSE: .inUse(address: address)
        case EACCES: .denied(address: address)
        default: .failed(address: address, reason: String(cString: strerror(error)))
        }
    }
}

final class StreamSockets: StreamListener {
    let connections: AsyncStream<any HostStream>
    private let continuation: AsyncStream<any HostStream>.Continuation
    private let queue: DispatchQueue
    private let sources: SourceSet

    init(descriptors: [Int32]) {
        (connections, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        let continuation = continuation
        let queue = DispatchQueue(label: "com.osmates.OSMates.forward.listener", qos: .userInitiated)
        self.queue = queue
        sources = SourceSet(
            descriptors.map { descriptor in
                let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
                source.setEventHandler {
                    while true {
                        var storage = sockaddr_storage()
                        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
                        let client = withUnsafeMutablePointer(to: &storage) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                Darwin.accept(descriptor, $0, &length)
                            }
                        }
                        guard client >= 0 else { return }
                        Sockets.configure(client)
                        Sockets.setNonBlocking(client)
                        _ = Sockets.set(client, IPPROTO_TCP, TCP_NODELAY, 1)
                        guard let peer = Sockets.peer(of: storage) else {
                            Darwin.close(client)
                            continue
                        }
                        continuation.yield(DescriptorStream(descriptor: client, peer: peer))
                    }
                }
                source.setCancelHandler { Darwin.close(descriptor) }
                source.activate()
                return source
            })
    }

    func stop() {
        queue.async { [sources, continuation] in
            sources.cancel()
            continuation.finish()
        }
    }

    deinit {
        sources.cancel()
        continuation.finish()
    }
}

final class DatagramSockets: DatagramListener {
    let datagrams: AsyncStream<HostDatagram>
    private let continuation: AsyncStream<HostDatagram>.Continuation
    private let queue: DispatchQueue
    private let descriptors: [Int32]
    private let sources: SourceSet
    // A datagram to ::1 may be 65,527 bytes, which the forward drops as larger than one to 127.0.0.1.
    static let buffer = 65_536

    init(descriptors: [Int32]) {
        self.descriptors = descriptors
        (datagrams, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1024))
        let continuation = continuation
        let queue = DispatchQueue(label: "com.osmates.OSMates.forward.datagrams", qos: .userInitiated)
        self.queue = queue
        sources = SourceSet(
            descriptors.map { descriptor in
                let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
                source.setEventHandler {
                    var buffer = [UInt8](repeating: 0, count: Self.buffer)
                    while true {
                        var storage = sockaddr_storage()
                        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
                        let count = withUnsafeMutablePointer(to: &storage) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
                            }
                        }
                        guard count >= 0 else { return }
                        guard let peer = Sockets.peer(of: storage) else { continue }
                        continuation.yield(HostDatagram(data: Data(buffer.prefix(count)), peer: peer))
                    }
                }
                source.setCancelHandler { Darwin.close(descriptor) }
                source.activate()
                return source
            })
    }

    func send(_ data: Data, to peer: HostPeer) async throws {
        let index: Int
        switch peer.address {
        case .ipv4: index = 0
        case .ipv6: index = 1
        }
        let descriptor = descriptors[index]
        let sent: Int = await withCheckedContinuation { continuation in
            queue.async { [sources] in
                guard !sources.isCancelled(index) else { return continuation.resume(returning: -1) }
                let result = Self.withPeerAddress(peer) { address, length in
                    data.withUnsafeBytes { sendto(descriptor, $0.baseAddress, $0.count, 0, address, length) }
                }
                continuation.resume(returning: result)
            }
        }
        guard sent >= 0 else { throw POSIXError.current }
    }

    private static func withPeerAddress<Result>(
        _ peer: HostPeer, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result
    ) -> Result {
        switch peer.address {
        case .ipv4(let ipv4):
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = peer.port.bigEndian
            address.sin_addr.s_addr = ipv4.value.bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case .ipv6(let ipv6):
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = peer.port.bigEndian
            withUnsafeMutableBytes(of: &address.sin6_addr) { $0.copyBytes(from: ipv6.bytes) }
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
    }

    func stop() {
        queue.async { [sources, continuation] in
            sources.cancel()
            continuation.finish()
        }
    }

    deinit {
        sources.cancel()
        continuation.finish()
    }
}
