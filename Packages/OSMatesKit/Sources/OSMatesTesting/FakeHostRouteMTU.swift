import OSMatesApplication
import OSMatesDomain
import Synchronization

// Routes known at once, or looked up and kept waiting until the test answers; it keeps what it was asked.
public final class FakeHostRouteMTU: HostRouteMTU {
    private struct State {
        var known: RouteMTU?
        var asked: [IPAddress] = []
        var waiting: [(address: IPAddress, found: @Sendable (RouteMTU) -> Void)] = []
    }

    private let state: Mutex<State>

    // Nil: every route waits for `answer`.
    public init(known: RouteMTU? = .unavailable) {
        state = Mutex(State(known: known))
    }

    public var asked: [IPAddress] {
        state.withLock { $0.asked }
    }

    public var waiting: [IPAddress] {
        state.withLock { $0.waiting.map(\.address) }
    }

    public func known(toward address: IPAddress) -> RouteMTU? {
        state.withLock { state in
            state.asked.append(address)
            return state.known
        }
    }

    public func lookUp(toward address: IPAddress, found: @escaping @Sendable (RouteMTU) -> Void) {
        state.withLock { $0.waiting.append((address, found)) }
    }

    // Later questions know the answer at once.
    public func answer(_ route: RouteMTU) {
        let waiting = state.withLock { state in
            state.known = route
            defer { state.waiting = [] }
            return state.waiting
        }
        for lookUp in waiting { lookUp.found(route) }
    }
}
