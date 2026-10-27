import Foundation
import OSMatesApplication
import Synchronization

// osmatesd's LaunchAgent as a test has macOS answer: registered, refused a number of times as launchd still removes the
// old job, or waiting for approval (ADR-0093 point 9).
public final class FakeLaunchAgentControl: LaunchAgentControl {
    private struct State {
        var status = LaunchAgentStatus.enabled
        var alreadyRegisteredAnswers = 0
        var requiresApproval = false
        var registeredBuild: String?
        var calls: [String] = []
        var onRegister: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    public init(registeredBuild: String? = nil) {
        state.withLock { $0.registeredBuild = registeredBuild }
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
