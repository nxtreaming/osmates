import Foundation

// Where a shared network's NAT sends the guests' traffic out of the Mac: the routing table's default interface, or the
// tunnel the Mac's internet route enters, such as a VPN's utun. vmnet takes the external interface only as it makes a
// network, so a network made for one uplink is made again for another (ADR-0078 point 12, amended).
public enum NetworkUplink: Codable, Hashable, Sendable, CustomStringConvertible {
    case `default`
    // No MTU: a link keeps its first, so a network made for a new MTU would only cost the guest its address.
    case tunnel(interface: String)

    public init(route: HostRoute?) {
        guard let route, route.isTunnel else {
            self = .default
            return
        }
        self = .tunnel(interface: route.interface)
    }

    public var interface: String? {
        if case .tunnel(let interface) = self { interface } else { nil }
    }

    public var description: String {
        switch self {
        case .default: "the Mac's default route"
        case .tunnel(let interface): "\(interface), a tunnel"
        }
    }
}

extension NetworkSpec {
    public func following(_ uplink: NetworkUplink) -> NetworkSpec {
        guard mode == .shared, externalInterface == nil, let interface = uplink.interface else { return self }
        var spec = self
        spec.externalInterface = interface
        return spec
    }

    // Whether the uplink changes the network a run makes from this spec.
    public var followsUplink: Bool {
        mode == .shared && externalInterface == nil
    }

    // Only below Ethernet's 1500, as on PPPoE or in a VPN, and never under IPv6's 1280; nil leaves vmnet's 1500.
    public static func linkMTU(route mtu: Int?) -> Int? {
        guard let mtu, mtu < mtus.upperBound else { return nil }
        return max(mtu, mtus.lowerBound)
    }
}
