import OSMatesDomain
import Synchronization

// The routing table and clock an adapter's route lookups read, as a test sets them; it keeps what it was asked.
public final class FakeRouteTable: Sendable {
    private struct State {
        var mtu: Int?
        var asked: [IPAddress] = []
        var now = ContinuousClock.now
        var duringNextLookUp: (@Sendable () -> Void)?
    }

    private let state: Mutex<State>

    public init(mtu: Int?) {
        state = Mutex(State(mtu: mtu))
    }

    public var asked: [IPAddress] {
        state.withLock { $0.asked }
    }

    public func set(_ mtu: Int?) {
        state.withLock { $0.mtu = mtu }
    }

    public func advance(by duration: Duration) {
        state.withLock { $0.now += duration }
    }

    public func now() -> ContinuousClock.Instant {
        state.withLock { $0.now }
    }

    // Runs after the next lookup read the table and before it returns, as a path change that lands mid-lookup.
    public func duringNextLookUp(_ action: @escaping @Sendable () -> Void) {
        state.withLock { $0.duringNextLookUp = action }
    }

    public func lookUp(_ address: IPAddress) -> Int? {
        let (mtu, action) = state.withLock { state in
            state.asked.append(address)
            defer { state.duringNextLookUp = nil }
            return (state.mtu, state.duringNextLookUp)
        }
        action?()
        return mtu
    }
}
