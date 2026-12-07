import OSMatesDomain
import Synchronization

// The specs a worker makes one run's networks of its own from, each for the Mac's uplink as it joins. A guest's link
// takes its MTU only as it starts, so every network of a run whose link takes the network's MTU keeps the first one's
// (ADR-0078 point 12, amended).
public final class RunNetworkSpecs: Sendable {
    public enum Link: Sendable {
        // An engine's device and a filtered run's file handle stay at 1500; the filter clamps TCP instead (ADR-0086).
        case fixedMTU
        // A direct run's attachment, whose link takes the network's MTU; `route` is nil when it could not be read.
        case networkMTU(route: Int?)
    }

    // nil until the first network; then that network's MTU, nil for vmnet's 1500.
    private let firstMTU = Mutex<Int??>(nil)

    public init() {}

    public func spec(_ own: NetworkSpec, for uplink: NetworkUplink, link: Link) -> NetworkSpec {
        var spec = own.following(uplink)
        guard case .networkMTU(let route) = link, own.followsUplink else { return spec }
        spec.mtu = firstMTU.withLock { first in
            if let first { return first }
            let mtu = own.mtu ?? NetworkSpec.linkMTU(route: route)
            first = .some(mtu)
            return mtu
        }
        return spec
    }
}
