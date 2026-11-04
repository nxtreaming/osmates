import Darwin
import Foundation
import Network
import OSMatesDomain
import SystemConfiguration

private typealias HostIP = OSMatesDomain.IPAddress

// Read for each connection: machine networks come and go (ADR-0151 point 2).
enum HostInterfaces {
    // Every address with its prefix, from getifaddrs.
    static func ranges() -> [HostInterfaceRange] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var found: [HostInterfaceRange] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, let mask = entry.pointee.ifa_netmask else { continue }
            let flags = Int32(entry.pointee.ifa_flags)
            let name = String(cString: entry.pointee.ifa_name)
            guard let ip = ipAddress(address), let length = prefixLength(mask, family: address.pointee.sa_family)
            else { continue }
            found.append(
                HostInterfaceRange(
                    interface: name, address: ip, prefixLength: length, isLoopback: flags & IFF_LOOPBACK != 0,
                    isPointToPoint: flags & IFF_POINTOPOINT != 0))
        }
        return found
    }

    // The interfaces of the Mac's network services, as System Settings lists them.
    static func services() -> Set<String> {
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return Set(interfaces.compactMap { SCNetworkInterfaceGetBSDName($0) as String? })
    }

    static func ipAddress(_ socket: UnsafePointer<sockaddr>) -> OSMatesDomain.IPAddress? {
        switch Int32(socket.pointee.sa_family) {
        case AF_INET:
            let address = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            return .ipv4(OSMatesDomain.IPv4Address(UInt32(bigEndian: address.s_addr)))
        case AF_INET6:
            var address = socket.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return OSMatesDomain.IPv6Address(bytes: withUnsafeBytes(of: &address) { Array($0) }).map(HostIP.ipv6)
        default:
            return nil
        }
    }

    private static func prefixLength(_ mask: UnsafePointer<sockaddr>, family: sa_family_t) -> Int? {
        switch Int32(family) {
        case AF_INET:
            let value = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            return UInt32(bigEndian: value).nonzeroBitCount
        case AF_INET6:
            var value = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return withUnsafeBytes(of: &value) { $0.reduce(0) { $0 + $1.nonzeroBitCount } }
        default:
            return nil
        }
    }

    // What Network.framework knows of an accepted connection before it starts, so before any TLS.
    static func peer(of connection: NWConnection) -> DevicePeer? {
        guard case .hostPort(let host, _) = connection.endpoint else { return nil }
        let (remote, scope) = address(of: host)
        guard let remote else { return nil }
        let path = connection.currentPath
        var local: HostIP?
        if case .hostPort(let localHost, _)? = path?.localEndpoint {
            local = address(of: localHost).address
        }
        return DevicePeer(
            remote: remote, remoteScope: scope, local: local, interface: path?.availableInterfaces.first?.name)
    }

    private static func address(of host: NWEndpoint.Host) -> (address: HostIP?, scope: String?) {
        switch host {
        case .ipv4(let address):
            return (HostIP(String(describing: address)), nil)
        case .ipv6(let address):
            var text = String(describing: address)
            if let percent = text.firstIndex(of: "%") {
                text = String(text[..<percent])
            }
            return (HostIP(text), address.interface?.name)
        case .name:
            return (nil, nil)
        @unknown default:
            return (nil, nil)
        }
    }
}
