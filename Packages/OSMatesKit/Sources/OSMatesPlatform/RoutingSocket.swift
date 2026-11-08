import Darwin
import OSMatesDomain

// One RTM_GET (route(4)), which sends nothing toward the destination: what `route -n get` prints.
enum RoutingSocket {
    struct Route: Hashable, Sendable {
        var interface: String?
        // rmx_mtu, which is 0 when the route sets none.
        var mtu: Int
    }

    // Nil when there is no route or the lookup fails.
    static func get(_ destination: IPAddress) -> Route? {
        let isIPv6 = destination.bytes.count == 16
        let family = isIPv6 ? AF_INET6 : AF_INET
        let socket = Darwin.socket(PF_ROUTE, SOCK_RAW, family)
        guard socket >= 0 else { return nil }
        defer { close(socket) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let headerSize = MemoryLayout<rt_msghdr>.size
        let addressSize = isIPv6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size
        let linkSize = MemoryLayout<sockaddr_dl>.size
        var request = [UInt8](repeating: 0, count: headerSize + addressSize + linkSize)
        let sequence = Int32.random(in: 1...Int32.max)
        let process = getpid()
        request.withUnsafeMutableBytes { bytes in
            var header = rt_msghdr()
            header.rtm_msglen = UInt16(bytes.count)
            header.rtm_version = UInt8(RTM_VERSION)
            header.rtm_type = UInt8(RTM_GET)
            header.rtm_addrs = RTA_DST | RTA_IFP
            header.rtm_pid = process
            header.rtm_seq = sequence
            bytes.storeBytes(of: header, as: rt_msghdr.self)
            switch destination {
            case .ipv4(let address):
                var socket = sockaddr_in()
                socket.sin_len = UInt8(addressSize)
                socket.sin_family = sa_family_t(AF_INET)
                socket.sin_addr = in_addr(s_addr: address.value.bigEndian)
                bytes.storeBytes(of: socket, toByteOffset: headerSize, as: sockaddr_in.self)
            case .ipv6(let address):
                var socket = sockaddr_in6()
                socket.sin6_len = UInt8(addressSize)
                socket.sin6_family = sa_family_t(AF_INET6)
                withUnsafeMutableBytes(of: &socket.sin6_addr) { $0.copyBytes(from: address.bytes) }
                bytes.storeBytes(of: socket, toByteOffset: headerSize, as: sockaddr_in6.self)
            }
            var link = sockaddr_dl()
            link.sdl_len = UInt8(linkSize)
            link.sdl_family = sa_family_t(AF_LINK)
            bytes.storeBytes(of: link, toByteOffset: headerSize + addressSize, as: sockaddr_dl.self)
        }
        guard request.withUnsafeBytes({ write(socket, $0.baseAddress, $0.count) }) == request.count else { return nil }

        var reply = [UInt8](repeating: 0, count: 2048)
        while true {
            let count = reply.withUnsafeMutableBytes { read(socket, $0.baseAddress, $0.count) }
            guard count >= headerSize else { return nil }
            let header = reply.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
            guard header.rtm_pid == process, header.rtm_seq == sequence else { continue }
            guard header.rtm_errno == 0, header.rtm_type == UInt8(RTM_GET) else { return nil }
            let interface =
                linkName(in: reply[headerSize..<min(count, Int(header.rtm_msglen))], addresses: header.rtm_addrs)
                ?? indexName(header.rtm_index)
            return Route(interface: interface, mtu: Int(header.rtm_rmx.rmx_mtu))
        }
    }

    // Addresses follow in bit order, each padded to 4 bytes; a sockaddr_dl's name length is at byte 5, its name at 8.
    private static func linkName(in bytes: ArraySlice<UInt8>, addresses: Int32) -> String? {
        var offset = bytes.startIndex
        for bit in 0..<RTAX_MAX where addresses & (1 << bit) != 0 {
            guard offset < bytes.endIndex else { return nil }
            let length = Int(bytes[offset])
            if 1 << bit == RTA_IFP {
                let end = min(offset + length, bytes.endIndex)
                guard length >= 8, offset + 8 <= end, bytes[offset + 1] == UInt8(AF_LINK) else { return nil }
                let nameLength = Int(bytes[offset + 5])
                guard nameLength > 0, offset + 8 + nameLength <= end else { return nil }
                return String(decoding: bytes[(offset + 8)..<(offset + 8 + nameLength)], as: UTF8.self)
            }
            offset += length == 0 ? 4 : (length + 3) & ~3
        }
        return nil
    }

    private static func indexName(_ index: UInt16) -> String? {
        guard index > 0 else { return nil }
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(UInt32(index), &name) != nil else { return nil }
        return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    // The interface's MTU from its link entry's if_data, for a route that sets none.
    static func interfaceMTU(_ interface: String) -> Int? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0 else { return nil }
        defer { freeifaddrs(addresses) }
        for entry in sequence(first: addresses, next: { $0?.pointee.ifa_next }).compactMap(\.self) {
            guard let address = entry.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_LINK,
                let data = entry.pointee.ifa_data, String(cString: entry.pointee.ifa_name) == interface
            else { continue }
            return Int(data.assumingMemoryBound(to: if_data.self).pointee.ifi_mtu)
        }
        return nil
    }
}
