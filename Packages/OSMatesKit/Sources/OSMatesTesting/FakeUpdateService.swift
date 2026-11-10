import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// An osmatesd as the app meets it during an update: its identity, its plan, what a drain does to it, and the machines
// it brings back (ADR-0093).
public final class FakeUpdateService: UpdateService {
    private struct State {
        var identity: ServiceIdentity
        var plan: UpdatePlan
        var drains: [(choices: [String: UpdateChoice], application: String)] = []
        var bringBack: [BringBack] = []
        var onDrain: (@Sendable (UpdatePlan) -> UpdatePlan)?
        var unreachable = 0
        var calls: [String] = []
    }

    public struct Unreachable: Error {}

    private let state: Mutex<State>

    public init(identity: ServiceIdentity, plan: UpdatePlan = UpdatePlan(phase: .serving, room: 1 << 40, items: [])) {
        state = Mutex(State(identity: identity, plan: plan))
    }

    public var drains: [(choices: [String: UpdateChoice], application: String)] {
        state.withLock { $0.drains }
    }

    // "identity", "plan", "drain" and "bringBackStatus", in order.
    public var calls: [String] {
        state.withLock { $0.calls }
    }

    public func set(identity: ServiceIdentity) {
        state.withLock { $0.identity = identity }
    }

    public func set(plan: UpdatePlan) {
        state.withLock { $0.plan = plan }
    }

    public func set(bringBack: [BringBack]) {
        state.withLock { $0.bringBack = bringBack }
    }

    // What the plan becomes after a drain; by default it does not change.
    public func onDrain(_ change: @escaping @Sendable (UpdatePlan) -> UpdatePlan) {
        state.withLock { $0.onDrain = change }
    }

    // The next `count` identity requests fail, as while no osmatesd answers.
    public func failIdentity(times count: Int) {
        state.withLock { $0.unreachable = count }
    }

    public func identity() async throws -> ServiceIdentity {
        try state.withLock { state in
            state.calls.append("identity")
            if state.unreachable > 0 {
                state.unreachable -= 1
                throw Unreachable()
            }
            return state.identity
        }
    }

    public func plan() async throws -> UpdatePlan {
        state.withLock { state in
            state.calls.append("plan")
            return state.plan
        }
    }

    public func drain(_ choices: [String: UpdateChoice], application: String, unattended: Bool) async throws
        -> UpdatePlan
    {
        state.withLock { state in
            state.calls.append(unattended ? "drain unattended" : "drain")
            state.drains.append((choices, application))
            if let change = state.onDrain {
                state.plan = change(state.plan)
            }
            return state.plan
        }
    }

    public func bringBackStatus() async throws -> [BringBack] {
        state.withLock { state in
            state.calls.append("bringBackStatus")
            return state.bringBack
        }
    }
}
