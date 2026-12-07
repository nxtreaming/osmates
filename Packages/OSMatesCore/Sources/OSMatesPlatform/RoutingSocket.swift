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

    struct IPv4Route: Hashable, Sendable {
        var destination: IPv4Subnet
        var interface: String
    }

    // The routing table's IPv4 routes that are up, as `netstat -rn -f inet` lists them (sysctl NET_RT_DUMP): each by
    // its destination and mask, a host route as a /32. Empty when the table cannot be read.
    static func ipv4Routes() -> [IPv4Route] {
        var names: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        var table = [UInt8]()
        // The table can grow between the size and the read.
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&names, UInt32(names.count), nil, &size, nil, 0) == 0 else { return [] }
            size += size / 8 + 1024
            table = [UInt8](repeating: 0, count: size)
            let read = table.withUnsafeMutableBytes { bytes in
                sysctl(&names, UInt32(names.count), bytes.baseAddress, &size, nil, 0)
            }
            if read == 0 {
                table.removeSubrange(size...)
                break
            }
            guard errno == ENOMEM else { return [] }
            table = []
        }
        var routes: [IPv4Route] = []
        let headerSize = MemoryLayout<rt_msghdr>.size
        var offset = 0
        while offset + headerSize <= table.count {
            let header = table.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self) }
            let length = Int(header.rtm_msglen)
            guard length >= headerSize, offset + length <= table.count else { break }
            defer { offset += length }
            guard header.rtm_flags & RTF_UP != 0, let interface = indexName(header.rtm_index),
                let destination = destination(
                    in: table[(offset + headerSize)..<(offset + length)], addresses: header.rtm_addrs,
                    isHost: header.rtm_flags & RTF_HOST != 0)
            else { continue }
            routes.append(IPv4Route(destination: destination, interface: interface))
        }
        return routes
    }

    // A destination's sockaddr_in holds its address at bytes 4 to 8; a netmask's sockaddr is cut after its last byte
    // that is not zero, to none for a default route's.
    private static func destination(in bytes: ArraySlice<UInt8>, addresses: Int32, isHost: Bool) -> IPv4Subnet? {
        var address: UInt32?
        var mask: UInt32?
        var offset = bytes.startIndex
        for bit in 0..<RTAX_MAX where addresses & (1 << bit) != 0 {
            guard offset < bytes.endIndex else { break }
            let length = Int(bytes[offset])
            let end = min(offset + length, bytes.endIndex)
            let value = (0..<4).reduce(UInt32(0)) { value, index in
                let at = offset + 4 + index
                return value << 8 | UInt32(at < end ? bytes[at] : 0)
            }
            if 1 << bit == RTA_DST {
                guard end - offset >= 8, bytes[offset + 1] == UInt8(AF_INET) else { return nil }
                address = value
            } else if 1 << bit == RTA_NETMASK {
                mask = value
            }
            offset += length == 0 ? 4 : (length + 3) & ~3
        }
        guard let address else { return nil }
        let prefixLength = isHost ? 32 : (~(mask ?? UInt32.max)).leadingZeroBitCount
        return IPv4Subnet(containing: IPv4Address(address), prefixLength: prefixLength)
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

    // The route's MTU, or its interface's when the route sets none; nil without a route.
    static func mtu(toward destination: IPAddress) -> Int? {
        guard let route = get(destination) else { return nil }
        if route.mtu > 0 { return route.mtu }
        return route.interface.flatMap(interfaceMTU)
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
