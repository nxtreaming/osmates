import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// osmatesd's side of an update as a test scripts it: its identity, what a message of another build makes of it, and the
// announcements of workers of another build (ADR-0093).
public final class FakeUpdateHost: UpdateHost {
    private struct State {
        var identity: ServiceIdentity
        var plan = UpdatePlan(phase: .serving, room: 1 << 40, items: [])
        var otherBuilds: [String] = []
        var restartsOnOtherBuild = false
        var announcements: [ForeignWorker] = []
        var controls: [any ForeignControl] = []
        var drains: [(choices: [String: UpdateChoice], application: String, caller: String)] = []
        var appRequests = 0
    }

    private let state: Mutex<State>

    public init(
        identity: ServiceIdentity = ServiceIdentity(
            build: AppBuild(version: "0.2.0", signature: "aaaa1111"), application: "/Applications/OSMates.app",
            processIdentifier: 1, phase: .serving)
    ) {
        state = Mutex(State(identity: identity))
    }

    public var otherBuilds: [String] { state.withLock { $0.otherBuilds } }
    public var announcements: [ForeignWorker] { state.withLock { $0.announcements } }
    public var controls: [any ForeignControl] { state.withLock { $0.controls } }
    public var appRequests: Int { state.withLock { $0.appRequests } }

    public var drains: [(choices: [String: UpdateChoice], application: String, caller: String)] {
        state.withLock { $0.drains }
    }

    // A message of another build makes it answer restarting, as an outdated osmatesd that holds nothing does.
    public func restartOnOtherBuild() {
        state.withLock { $0.restartsOnOtherBuild = true }
    }

    public func set(plan: UpdatePlan) {
        state.withLock { $0.plan = plan }
    }

    public func identity() async -> ServiceIdentity {
        state.withLock { $0.identity }
    }

    public func plan() async -> UpdatePlan {
        state.withLock { $0.plan }
    }

    public func drain(_ choices: [String: UpdateChoice], application: String, caller: String) async throws
        -> UpdatePlan
    {
        state.withLock { state in
            state.drains.append((choices, application, caller))
            return state.plan
        }
    }

    public func bringBackStatus() async -> [BringBack] {
        []
    }

    public func noteOtherBuild(_ build: String) async -> ServiceIdentity {
        state.withLock { state in
            state.otherBuilds.append(build)
            var identity = state.identity
            if state.restartsOnOtherBuild {
                identity.phase = .restarting
            }
            return identity
        }
    }

    public func announce(_ worker: ForeignWorker, control: any ForeignControl) async {
        state.withLock { state in
            state.announcements.append(worker)
            state.controls.append(control)
        }
    }

    public func noteAppRequest() async {
        state.withLock { $0.appRequests += 1 }
    }
}
