import OSMatesDomain

// The MTU of the Mac's route toward an address, which a filtered run's TCP handshakes are clamped to (ADR-0086).
public protocol HostRouteMTU: Sendable {
    // Nil until a lookup has read the route; never waits.
    func known(toward address: IPAddress) -> RouteMTU?
    // Never waits; `found` runs once, on a queue of the adapter's.
    func lookUp(toward address: IPAddress, found: @escaping @Sendable (RouteMTU) -> Void)
}

public enum RouteMTU: Hashable, Sendable {
    case mtu(Int)
    // No route, or the lookup failed.
    case unavailable
}
