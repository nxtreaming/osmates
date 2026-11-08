import Dispatch
import Network
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Route MTUs from RTM_GET, kept until the Mac's path changes and for at most 10 s (ADR-0086).
public final class SystemRouteMTU: HostRouteMTU {
    public typealias LookUp = @Sendable (OSMatesDomain.IPAddress) -> Int?

    // An interface's MTU can change without a path change.
    static let lifetime: Duration = .seconds(10)
    static let capacity = 4096
    // Past this, a path that keeps changing gets the last reading, not kept.
    static let attempts = 3

    private struct Entry {
        var mtu: RouteMTU
        var read: ContinuousClock.Instant
    }

    private struct State {
        var entries: [OSMatesDomain.IPAddress: Entry] = [:]
        var path = 0
    }

    private let read: LookUp
    private let now: @Sendable () -> ContinuousClock.Instant
    private let state = Mutex(State())
    private let lookUps = DispatchQueue(label: "com.osmates.route-mtu")
    private let monitor: NWPathMonitor?

    public convenience init() {
        self.init(lookUp: Self.routeMTU, now: { .now }, monitorsPath: true)
    }

    init(lookUp: @escaping LookUp, now: @escaping @Sendable () -> ContinuousClock.Instant, monitorsPath: Bool) {
        read = lookUp
        self.now = now
        monitor = monitorsPath ? NWPathMonitor() : nil
        monitor?.pathUpdateHandler = { [weak self] _ in self?.pathChanged() }
        // Not the lookups' queue: a change has to land while a lookup runs.
        monitor?.start(queue: DispatchQueue(label: "com.osmates.route-mtu.path"))
    }

    deinit {
        monitor?.cancel()
    }

    public func known(toward address: OSMatesDomain.IPAddress) -> RouteMTU? {
        let now = now()
        return state.withLock { state in
            state.entries[address].flatMap { now - $0.read < Self.lifetime ? $0.mtu : nil }
        }
    }

    public func lookUp(toward address: OSMatesDomain.IPAddress, found: @escaping @Sendable (RouteMTU) -> Void) {
        lookUps.async { [self] in found(fresh(address)) }
    }

    func pathChanged() {
        state.withLock { state in
            state.entries = [:]
            state.path += 1
        }
    }

    // A reading taken across a path change is read again, never kept.
    private func fresh(_ address: OSMatesDomain.IPAddress) -> RouteMTU {
        var mtu = RouteMTU.unavailable
        for _ in 0..<Self.attempts {
            if let known = known(toward: address) { return known }
            let path = state.withLock { $0.path }
            let started = now()
            mtu = read(address).map(RouteMTU.mtu) ?? .unavailable
            let kept = state.withLock { state -> Bool in
                guard state.path == path else { return false }
                if state.entries.count >= Self.capacity { state.entries = [:] }
                state.entries[address] = Entry(mtu: mtu, read: started)
                return true
            }
            if kept { return mtu }
        }
        return mtu
    }

    static let routeMTU: LookUp = { address in
        guard let route = RoutingSocket.get(address) else { return nil }
        if route.mtu > 0 { return route.mtu }
        return route.interface.flatMap(RoutingSocket.interfaceMTU)
    }
}
