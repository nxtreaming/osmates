import Foundation
import OSMatesApplication
import Synchronization

// osmatesd's LaunchAgent as a test has macOS answer: registered, refused a number of times as launchd still removes the
// old job, waiting for approval, or failing (ADR-0093 point 9, ADR-0106).
public final class FakeLaunchAgentControl: LaunchAgentControl {
    private struct State {
        var status = LaunchAgentStatus.enabled
        var alreadyRegisteredAnswers = 0
        var requiresApproval = false
        var nextFailure: LaunchAgentError?
        var registeredBuild: String?
        var calls: [String] = []
        var onRegister: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    public init(status: LaunchAgentStatus = .enabled, registeredBuild: String? = nil) {
        state.withLock {
            $0.status = status
            $0.registeredBuild = registeredBuild
        }
    }

    // "unregister", "register" and "register refused", in order.
    public var calls: [String] {
        state.withLock { $0.calls }
    }

    public func answerAlreadyRegistered(times: Int) {
        state.withLock { $0.alreadyRegisteredAnswers = times }
    }

    public func requireApproval() {
        state.withLock { $0.requiresApproval = true }
    }

    // The next registration fails with `error` and leaves the status as it was.
    public func answer(_ error: LaunchAgentError) {
        state.withLock { $0.nextFailure = error }
    }

    // What the person does in Login Items, or launchd once it removed a job.
    public func set(_ status: LaunchAgentStatus) {
        state.withLock { $0.status = status }
    }

    // What a registration does, as launchd starting the new osmatesd.
    public func onRegister(_ action: @escaping @Sendable () -> Void) {
        state.withLock { $0.onRegister = action }
    }

    public var status: LaunchAgentStatus {
        state.withLock { $0.status }
    }

    public func register() throws {
        let action = try state.withLock { state -> (@Sendable () -> Void)? in
            if state.alreadyRegisteredAnswers > 0 {
                state.alreadyRegisteredAnswers -= 1
                state.calls.append("register refused")
                throw LaunchAgentError.alreadyRegistered
            }
            state.calls.append("register")
            if let failure = state.nextFailure {
                state.nextFailure = nil
                throw failure
            }
            if state.requiresApproval {
                state.status = .requiresApproval
                throw LaunchAgentError.requiresApproval
            }
            state.status = .enabled
            return state.onRegister
        }
        action?()
    }

    public func unregister() async throws {
        state.withLock { state in
            state.calls.append("unregister")
            state.status = .notRegistered
        }
    }

    public var registeredBuild: String? {
        state.withLock { $0.registeredBuild }
    }

    public func recordRegistration(by build: String) {
        state.withLock { $0.registeredBuild = build }
    }
}
