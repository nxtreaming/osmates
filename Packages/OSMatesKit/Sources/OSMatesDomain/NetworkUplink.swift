import Foundation

// Where a shared network's NAT sends the guests' traffic out of the Mac: the routing table's default interface, or the
// tunnel the Mac's internet route enters, such as a VPN's utun. vmnet takes the external interface only as it makes a
// network, so a network made for one uplink is made again for another (ADR-0078 point 12, amended).
public enum NetworkUplink: Hashable, Sendable, CustomStringConvertible {
    case `default`
    // The tunnel's MTU, when the Mac could read it.
    case tunnel(interface: String, mtu: Int?)

    // The Mac's internet route and its interface's MTU.
    public init(route: HostRoute?, mtu: Int?) {
        guard let route, route.isTunnel else {
            self = .default
            return
        }
        self = .tunnel(interface: route.interface, mtu: mtu)
    }

    public var interface: String? {
        if case .tunnel(let interface, _) = self { interface } else { nil }
    }

    // At most Ethernet's, which a guest's link starts with.
    public var mtu: Int? {
        guard case .tunnel(_, let mtu?) = self else { return nil }
        return min(max(mtu, NetworkSpec.mtus.lowerBound), NetworkSpec.mtus.upperBound)
    }

    public var description: String {
        switch self {
        case .default: "the Mac's default route"
        case .tunnel(let interface, let mtu): "\(interface), a tunnel" + (mtu.map { " with MTU \($0)" } ?? "")
        }
    }
}

extension NetworkSpec {
    // A shared network that names no external interface sends through the uplink's tunnel. Only a network whose
    // guests' links take their MTU from it carries the tunnel's: an engine's device and a filtered run's file handle
    // stay at 1500, and the filter clamps TCP to the route's MTU instead (ADR-0086).
    public func following(_ uplink: NetworkUplink, carriesMTU: Bool) -> NetworkSpec {
        guard mode == .shared, externalInterface == nil, let interface = uplink.interface else { return self }
        var spec = self
        spec.externalInterface = interface
        if carriesMTU, spec.mtu == nil {
            spec.mtu = uplink.mtu
        }
        return spec
    }

    // Whether the uplink changes the network a run makes from this spec.
    public var followsUplink: Bool {
        mode == .shared && externalInterface == nil
    }
}
