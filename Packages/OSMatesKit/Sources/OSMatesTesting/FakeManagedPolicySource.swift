import Foundation
import OSMatesApplication
import OSMatesDomain

// The managed policy a test sets, read as osmatesd reads the managed preferences at each check.
public final class FakeManagedPolicySource: ManagedPolicySource {
    private let state: Locked<(policy: ManagedPolicy, reads: Int)>

    public init(_ policy: ManagedPolicy = .unmanaged) {
        state = Locked((policy, 0))
    }

    public var reads: Int {
        state.value.reads
    }

    public func set(_ policy: ManagedPolicy) {
        state.withLock { $0.policy = policy }
    }

    public func managedPolicy() -> ManagedPolicy {
        state.withLock { state in
            state.reads += 1
            return state.policy
        }
    }
}

extension OrganizationPolicy {
    public static func over(_ source: FakeManagedPolicySource) -> OrganizationPolicy {
        OrganizationPolicy(source: source)
    }
}
