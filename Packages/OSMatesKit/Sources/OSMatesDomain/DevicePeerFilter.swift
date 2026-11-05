import Foundation

// An address of one of the Mac's interfaces, with its prefix, as getifaddrs gives it.
public struct HostInterfaceRange: Hashable, Sendable {
    public var interface: String
    // The address the interface holds, and its prefix.
    public var address: IPAddress
    public var prefixLength: Int
    public var isLoopback: Bool
    public var isPointToPoint: Bool
    // getifaddrs' broadcast, which root can set apart from the mask.
    public var broadcast: IPv4Address?

    public init(
        interface: String, address: IPAddress, prefixLength: Int, isLoopback: Bool = false,
        isPointToPoint: Bool = false, broadcast: IPv4Address? = nil
    ) {
        self.interface = interface
        self.address = address
        self.prefixLength = prefixLength
        self.isLoopback = isLoopback
        self.isPointToPoint = isPointToPoint
        self.broadcast = broadcast
    }

    // `192.168.64.1/24`, as ifconfig shows it.
    public init?(
        interface: String, _ text: String, isLoopback: Bool = false, isPointToPoint: Bool = false,
        broadcast: IPv4Address? = nil
    ) {
        let parts = text.split(separator: "/")
        guard parts.count == 2, let address = IPAddress(parts[0]), let length = Int(parts[1]),
            IPRange(address: address, prefixLength: length) != nil
        else { return nil }
        self.init(
            interface: interface, address: address, prefixLength: length, isLoopback: isLoopback,
            isPointToPoint: isPointToPoint, broadcast: broadcast)
    }

    public var range: IPRange? { IPRange(address: address, prefixLength: prefixLength) }
}

// Who a connection to the Device listener is, before TLS: Network.framework knows it as soon as it is accepted.
public struct DevicePeer: Hashable, Sendable {
    public var remote: IPAddress
    // A link-local remote's interface.
    public var remoteScope: String?
    public var local: IPAddress?
    // The interface the connection arrived on.
    public var interface: String?

    public init(remote: IPAddress, remoteScope: String? = nil, local: IPAddress?, interface: String?) {
        self.remote = remote
        self.remoteScope = remoteScope
        self.local = local
        self.interface = interface
    }
}

// Interface types aren't filtered, so the person's VPN still connects (ADR-0151 point 2).
public struct DevicePeerFilter: Hashable, Sendable {
    public var interfaces: Set<String>
    public var ranges: [IPRange]

    public init(interfaces: Set<String> = [], ranges: [IPRange] = []) {
        self.interfaces = interfaces
        self.ranges = ranges
    }

    // vmnet's default networks take the first address of a /24 under 192.168/16 (vmnet.h).
    public static func make(
        machineRanges: [IPRange], hostRanges: [HostInterfaceRange], services: Set<String>
    ) -> DevicePeerFilter {
        var interfaces = Set<String>()
        for entry in hostRanges where !entry.isLoopback {
            if machineRanges.contains(where: { $0.contains(entry.address) }) {
                interfaces.insert(entry.interface)
            } else if !services.contains(entry.interface), !entry.isPointToPoint, isVmnetDefaultGateway(entry) {
                interfaces.insert(entry.interface)
            }
        }
        var ranges = machineRanges
        // A link-local address is the interface's alone, which the remote's scope names.
        for entry in hostRanges where interfaces.contains(entry.interface) {
            if case .ipv6(let address) = entry.address, address.isLinkLocal { continue }
            if let range = entry.range {
                ranges.append(range)
            }
        }
        return DevicePeerFilter(
            interfaces: interfaces, ranges: Array(Set(ranges)).sorted { $0.description < $1.description })
    }

    static func isVmnetDefaultGateway(_ entry: HostInterfaceRange) -> Bool {
        guard case .ipv4(let address) = entry.address, entry.prefixLength == 24 else { return false }
        let octets = address.octets
        return octets[0] == 192 && octets[1] == 168 && octets[3] == 1
    }

    // Unknown is closed: a peer without the path Network.framework gives every accepted connection is not admitted.
    public func admits(_ peer: DevicePeer) -> Bool {
        guard let local = peer.local, let interface = peer.interface else { return false }
        guard !interfaces.contains(interface) else { return false }
        if let scope = peer.remoteScope, interfaces.contains(scope) { return false }
        let remote = peer.remote.embeddedIPv4.map(IPAddress.ipv4) ?? peer.remote
        let localAddress = local.embeddedIPv4.map(IPAddress.ipv4) ?? local
        guard !ranges.contains(where: { $0.contains(remote) || $0.contains(peer.remote) }) else { return false }
        // On a direct run XNU still takes a guest's IPv6 to ::1 from any interface: loopback serves loopback alone.
        return localAddress.isLoopback == remote.isLoopback
    }
}
