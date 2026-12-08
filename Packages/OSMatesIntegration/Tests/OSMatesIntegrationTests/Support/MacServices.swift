import Darwin
import Foundation
import OSMatesDomain

// Services on the Mac's loopback, .1, LAN address and wildcard that a guest must or must not reach.
final class MacServices: @unchecked Sendable {
    enum Service: String, CaseIterable, Sendable {
        case loopback4, loopback6, gateway4, lan4, any4, any6
    }

    struct Received: Hashable, Sendable {
        var service: String
        var transport: String
        var text: String
    }

    let base: UInt16
    let gateway: String
    let lan: String?
    let bridge: String
    let bridge6: String?
    private let lock = NSLock()
    private var received: [Received] = []
    private var sockets: [Int32] = []
    private var running = true
    private var reader: Thread?
    // The connected pairs, whose errors are read at the end.
    private(set) var loopbackPair: (socket: Int32, local: UInt16, remote: UInt16) = (-1, 0, 0)
    private(set) var bridgePair: (socket: Int32, local: UInt16, remote: String)?

    var multicastPort: UInt16 { base + 6 }

    static func randomBase() -> UInt16 { UInt16.random(in: 20000...40000) }

    // `gateway` is the network's .1; the bridge is the interface that holds it.
    init(gateway: String, base: UInt16 = randomBase(), bridgeWithin wait: Duration? = .seconds(30)) async throws {
        self.base = base
        self.gateway = gateway
        let interfaces = Self.interfaces()
        guard let bridge = interfaces.first(where: { $0.address == gateway })?.name else {
            throw Failure(description: "no interface holds \(gateway)")
        }
        self.bridge = bridge
        lan = interfaces.first { $0.name != bridge && $0.isLAN }?.address
        if let wait {
            let pair = try await Self.bridgePair(on: bridge, port: base + 9, remotePort: base + 10, within: wait)
            bridge6 = pair.address
            bridgePair = (pair.socket, base + 9, pair.remote)
            sockets.append(pair.socket)
        } else {
            bridge6 = nil
        }
        do {
            try bindServices()
        } catch {
            for socket in sockets { close(socket) }
            throw error
        }
        let thread = Thread { [weak self] in self?.read() }
        reader = thread
        thread.start()
    }

    private func bindServices() throws {
        for (offset, service) in Service.allCases.enumerated() {
            let address: String? =
                switch service {
                case .loopback4: "127.0.0.1"
                case .loopback6: "::1"
                case .gateway4: gateway
                case .lan4: lan
                case .any4: "0.0.0.0"
                case .any6: "::"
                }
            guard let address else { continue }
            for type in [SOCK_DGRAM, SOCK_STREAM] {
                let socket = try Self.bound(address, port: base + UInt16(offset), type: type)
                sockets.append(socket)
                if type == SOCK_STREAM { listen(socket, 16) }
                tag[socket] = (service.rawValue, type == SOCK_DGRAM ? "udp" : "tcp")
            }
        }
        // [::1] alone beside a wildcard socket in ff02::1:2 on one port; udp6_input matches by port alone.
        let alone = try Self.bound("::1", port: multicastPort, type: SOCK_DGRAM, reusePort: true)
        let group = try Self.bound("::", port: multicastPort, type: SOCK_DGRAM, reusePort: true)
        var request = ipv6_mreq()
        inet_pton(AF_INET6, "ff02::1:2", &request.ipv6mr_multiaddr)
        request.ipv6mr_interface = if_nametoindex(bridge)
        setsockopt(group, IPPROTO_IPV6, IPV6_JOIN_GROUP, &request, socklen_t(MemoryLayout<ipv6_mreq>.size))
        sockets += [alone, group]
        tag[alone] = ("multicast-loopback6", "udp")
        tag[group] = ("multicast-any6", "udp")
        let pair = try Self.bound("127.0.0.1", port: base + 7, type: SOCK_DGRAM)
        sockets.append(pair)
        try Self.connect(pair, to: "127.0.0.1", port: base + 8)
        loopbackPair = (pair, base + 7, base + 8)
    }

    // The Mac's ULA on the network, as macOS made it: an address of its own, not the prefix's ::1.
    static func ula(on bridge: String) -> String? {
        interfaces().first { $0.name == bridge && $0.address.hasPrefix("fd") }?.address
    }

    // Every address of the bridge that holds `gateway`.
    static func addresses(onBridgeHolding gateway: String) -> [String] {
        let all = interfaces()
        guard let bridge = all.first(where: { $0.address == gateway })?.name else { return [] }
        return all.filter { $0.name == bridge }.map(\.address)
    }

    // The ULA of the bridge that holds `gateway`, the network's .1, retried each half second while macOS makes it.
    static func ula(ofBridgeHolding gateway: String, within wait: Duration = .seconds(30)) async throws -> String {
        let clock = SuspendingClock()
        let deadline = clock.now + wait
        while true {
            if let bridge = interfaces().first(where: { $0.address == gateway })?.name, let address = ula(on: bridge) {
                return address
            }
            guard clock.now < deadline else {
                throw Failure(description: "no bridge holding \(gateway) has a ULA within \(wait)")
            }
            try await clock.sleep(for: .milliseconds(500))
        }
    }

    // The bridge's non-link-local IPv6 address and a UDP socket on it, retried each half second.
    private static func bridgePair(on bridge: String, port: UInt16, remotePort: UInt16, within wait: Duration)
        async throws -> (address: String, socket: Int32, remote: String)
    {
        let clock = SuspendingClock()
        let deadline = clock.now + wait
        var problem = "no IPv6 address of the network on \(bridge)"
        while true {
            if let address = ula(on: bridge) {
                var bytes = [UInt8](repeating: 0, count: 16)
                inet_pton(AF_INET6, address, &bytes)
                bytes.replaceSubrange(8..<16, with: [0, 0, 0, 0, 0, 0, 0x77, 0x77])
                var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                inet_ntop(AF_INET6, bytes, &text, socklen_t(text.count))
                let unused = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                do {
                    let socket = try bound(address, port: port, type: SOCK_DGRAM)
                    do {
                        try connect(socket, to: unused, port: remotePort)
                    } catch {
                        close(socket)
                        throw error
                    }
                    return (address, socket, unused)
                } catch {
                    problem = "\(error)"
                }
            }
            guard clock.now < deadline else {
                throw Failure(description: "the UDP pair on \(bridge)'s IPv6 address within \(wait): \(problem)")
            }
            try await clock.sleep(for: .milliseconds(500))
        }
    }

    private var tag: [Int32: (service: String, transport: String)] = [:]

    func stop() {
        lock.withLock { running = false }
        for socket in sockets { close(socket) }
    }

    var datagrams: [Received] { lock.withLock { received } }

    // What reached `service` for nonce-tagged payloads: the labels, and TCP's accepted connections as "accepted".
    func labels(of service: String, nonce: String) -> Set<String> {
        Set(
            datagrams.filter { $0.service == service && ($0.text.hasPrefix(nonce) || $0.transport == "tcp") }.map {
                $0.transport == "tcp" ? "tcp" : String($0.text.dropFirst(nonce.count + 1))
            })
    }

    static func error(of socket: Int32) -> Int32 {
        var value: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(socket, SOL_SOCKET, SO_ERROR, &value, &length)
        return value
    }

    private func read() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while lock.withLock({ running }) {
            var descriptors = sockets.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            guard poll(&descriptors, nfds_t(descriptors.count), 200) > 0 else { continue }
            for descriptor in descriptors where descriptor.revents & Int16(POLLIN) != 0 {
                guard let (service, transport) = tag[descriptor.fd] else { continue }
                if transport == "tcp" {
                    let accepted = accept(descriptor.fd, nil, nil)
                    if accepted >= 0 { close(accepted) }
                    lock.withLock { received.append(Received(service: service, transport: "tcp", text: "accepted")) }
                } else {
                    let count = recv(descriptor.fd, &buffer, buffer.count, MSG_DONTWAIT)
                    guard count > 0 else { continue }
                    let text = String(decoding: buffer[0..<count], as: UTF8.self)
                    lock.withLock { received.append(Received(service: service, transport: "udp", text: text)) }
                }
            }
        }
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    struct Interface {
        var name: String
        var address: String
        var flags: Int32
        var isLAN: Bool { flags & IFF_LOOPBACK == 0 && flags & IFF_POINTOPOINT == 0 && !address.contains(":") }
    }

    static func interfaces() -> [Interface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [Interface] = []
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap(\.self) {
            guard let address = entry.pointee.ifa_addr else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            guard [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)),
                getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            found.append(
                Interface(
                    name: String(cString: entry.pointee.ifa_name), address: String(text.prefix { $0 != "%" }),
                    flags: Int32(entry.pointee.ifa_flags)))
        }
        return found
    }

    static func bound(_ address: String, port: UInt16, type: Int32, reusePort: Bool = false) throws -> Int32 {
        let six = address.contains(":")
        let socket = Darwin.socket(six ? AF_INET6 : AF_INET, type, 0)
        var one: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        if reusePort { setsockopt(socket, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size)) }
        if six { setsockopt(socket, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size)) }
        let result = withAddress(address, port: port) { bind(socket, $0, $1) }
        guard result == 0 else {
            close(socket)
            throw Failure(description: "bind \(address):\(port): \(String(cString: strerror(errno)))")
        }
        return socket
    }

    static func connect(_ socket: Int32, to address: String, port: UInt16) throws {
        guard withAddress(address, port: port, { Darwin.connect(socket, $0, $1) }) == 0 else {
            throw Failure(description: "connect \(address):\(port): \(String(cString: strerror(errno)))")
        }
    }

    static func withAddress(_ address: String, port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32)
        -> Int32
    {
        if address.contains(":") {
            var value = sockaddr_in6()
            value.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            value.sin6_family = sa_family_t(AF_INET6)
            value.sin6_port = port.bigEndian
            inet_pton(AF_INET6, address, &value.sin6_addr)
            return withUnsafePointer(to: &value) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        var value = sockaddr_in()
        value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        value.sin_family = sa_family_t(AF_INET)
        value.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &value.sin_addr)
        return withUnsafePointer(to: &value) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }
}
