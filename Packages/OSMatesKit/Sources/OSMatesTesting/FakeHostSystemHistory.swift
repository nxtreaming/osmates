import OSMatesApplication
import OSMatesDomain
import Synchronization

// The Mac's macOS as a test sets it, and the one a guest network last connected on (ADR-0104).
public final class FakeHostSystemHistory: HostSystemHistory {
    private let state: Mutex<(current: HostSystem, last: HostSystem?)>

    public init(current: HostSystem, last: HostSystem? = nil) {
        state = Mutex((current, last))
    }

    public func current() -> HostSystem {
        state.withLock { $0.current }
    }

    public func lastNetworked() -> HostSystem? {
        state.withLock { $0.last }
    }

    public func recordNetworked(_ system: HostSystem) {
        state.withLock { $0.last = system }
    }

    public func set(current: HostSystem) {
        state.withLock { $0.current = current }
    }
}
