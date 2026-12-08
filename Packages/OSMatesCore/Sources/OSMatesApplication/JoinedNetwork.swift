import OSMatesDomain

// The network a machine's run links its device to, which a join after the Mac woke or osmatesd restarted keeps while
// the lease it came from and the uplink it was made for stay (ADR-0086 point 2, ADR-0109 point 8). The join starts
// only a new interface on it, so the egress filter keeps what it validated of the guest. A new network comes with a
// new lease, a new uplink (ADR-0078 point 12, amended), after the run left its network, or when the one the run has
// starts no interface.
public actor JoinedNetwork<Network: AnyObject & Sendable> {
    private let make: @Sendable (NetworkLease?, NetworkUplink) async throws -> Network
    private let refused: @Sendable (any Error) -> Void
    private var current: (network: Network, lease: NetworkLease?, uplink: NetworkUplink)?

    // `make` gets the network a lease names, with nil for a network of the worker's own, made for the uplink; `refused`
    // hears why the network a join kept started no interface.
    public init(
        make: @escaping @Sendable (NetworkLease?, NetworkUplink) async throws -> Network,
        refused: @escaping @Sendable (any Error) -> Void = { _ in }
    ) {
        self.make = make
        self.refused = refused
    }

    // The run left the network for osmatesd to make it again; the next join makes one (ADR-0078, amended 2026-12-08).
    public func leave() {
        current = nil
    }

    public func join<Interface: Sendable>(
        lease: NetworkLease?, uplink: NetworkUplink = .default, start: @Sendable (Network) async throws -> Interface
    ) async throws -> (network: Network, interface: Interface) {
        if let current, current.lease == lease, current.uplink == uplink {
            do {
                return (current.network, try await start(current.network))
            } catch {
                refused(error)
            }
        }
        let network = try await make(lease, uplink)
        let interface = try await start(network)
        current = (network, lease, uplink)
        return (network, interface)
    }
}
