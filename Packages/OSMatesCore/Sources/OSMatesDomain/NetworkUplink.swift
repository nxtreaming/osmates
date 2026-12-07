import Foundation

// Where a shared network's NAT sends the guests' traffic out of the Mac: the routing table's default interface, or the
// tunnel the Mac's internet route enters, such as a VPN's utun. vmnet takes the external interface only as it makes a
// network, so a network made for one uplink is made again for another (ADR-0078 point 12, amended). The route's MTU is
// no part of it: a guest's link keeps the MTU it started with, so a new MTU alone would only cost the guest its address.
public enum NetworkUplink: Hashable, Sendable, CustomStringConvertible {
    case `default`
    case tunnel(interface: String)

    // The Mac's internet route.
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
    // A shared network that names no external interface sends through the uplink's tunnel.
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

    // The MTU a network whose guests' links take theirs from it gets from the Mac's internet route: the route's below
    // Ethernet's 1500, as on PPPoE or in a VPN, never under IPv6's 1280; nil for vmnet's 1500.
    public static func linkMTU(route mtu: Int?) -> Int? {
        guard let mtu, mtu < mtus.upperBound else { return nil }
        return max(mtu, mtus.lowerBound)
    }
}
