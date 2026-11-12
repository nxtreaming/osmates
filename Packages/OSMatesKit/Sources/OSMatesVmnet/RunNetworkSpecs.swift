import OSMatesDomain
import Synchronization

// The specs a worker makes one run's networks of its own from, each for the Mac's uplink as it joins. A guest's link
// takes its MTU only as it starts, so every network of a run whose link takes the network's MTU keeps the first one's
// (ADR-0078 point 12, amended).
public final class RunNetworkSpecs: Sendable {
    // nil until the first network; then that network's MTU, nil for vmnet's 1500.
    private let firstMTU = Mutex<Int??>(nil)

    public init() {}

    public func spec(_ own: NetworkSpec, for uplink: NetworkUplink, carriesMTU: Bool) -> NetworkSpec {
        var spec = own.following(uplink, carriesMTU: carriesMTU)
        guard carriesMTU, own.followsUplink else { return spec }
        spec.mtu = firstMTU.withLock { first in
            if let first { return first }
            first = .some(spec.mtu)
            return spec.mtu
        }
        return spec
    }
}
