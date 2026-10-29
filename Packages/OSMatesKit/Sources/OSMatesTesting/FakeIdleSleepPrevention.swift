import OSMatesApplication
import Synchronization

// Whether the worker keeps the Mac awake, each change in order (ADR-0109).
public final class FakeIdleSleepPrevention: IdleSleepPrevention {
    private let changes = Mutex<[(prevents: Bool, reason: String)]>([])

    public init() {}

    public var states: [Bool] {
        changes.withLock { $0.map(\.prevents) }
    }

    public var reasons: [String] {
        changes.withLock { $0.map(\.reason) }
    }

    public var prevents: Bool {
        states.last ?? false
    }

    public func prevent(_ prevents: Bool, reason: String) {
        changes.withLock { changes in
            guard changes.last?.prevents ?? false != prevents else { return }
            changes.append((prevents, reason))
        }
    }
}
