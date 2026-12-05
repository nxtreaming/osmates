import OSMatesApplication
import OSMatesDomain

// The background service as the library, its Agents destinations, Settings > General and the welcome name it: each
// problem with its own next step (ADR-0232). A copy on a read-only volume shows no window, since the app asks to move
// it before any (ADR-0213), so it has no state here.
public enum BackgroundServiceState: Hashable, Sendable {
    case running
    // Never turned on for this account, or turned off in Settings > General.
    case off
    case waitingForApproval
    case didNotStart(LaunchAgentError)
    case missingFromApp
    // Turned on, but osmatesd doesn't answer.
    case notResponding(Explanation)

    // The last registration's failure wins over a status macOS has not changed yet, as `BackgroundServiceProblem`
    // reads them for `--register-daemon` (ADR-0106).
    public init(status: LaunchAgentStatus, failure: LaunchAgentError?, connectionProblem: Explanation? = nil) {
        if status == .enabled {
            self = connectionProblem.map { .notResponding($0) } ?? .running
            return
        }
        switch failure {
        case .missingFromApp?:
            self = .missingFromApp
        case .requiresApproval?:
            self = .waitingForApproval
        case .failed(let reason)? where status != .requiresApproval:
            self = .didNotStart(.failed(reason))
        case .alreadyRegistered? where status == .notRegistered:
            self = .didNotStart(.alreadyRegistered)
        default:
            self = status == .requiresApproval ? .waitingForApproval : .off
        }
    }

    // In the order they show, the next step last.
    public var actions: [BackgroundServiceAction] {
        switch self {
        case .running: []
        case .off: [.turnOn]
        case .waitingForApproval: [.openLoginItems]
        case .didNotStart: [.registerAgain]
        case .missingFromApp: [.openDownloadPage]
        case .notResponding: [.collectDiagnostics, .reconnect]
        }
    }
}

// What each surface's buttons do; the app performs them (ADR-0232).
public enum BackgroundServiceAction: String, Hashable, Sendable, CaseIterable {
    case turnOn
    case openLoginItems
    // Try Again after macOS's failure.
    case registerAgain
    case openDownloadPage
    // Try Again while osmatesd doesn't answer.
    case reconnect
    case collectDiagnostics

    // Waits while a registration runs.
    public var registers: Bool {
        self == .turnOn || self == .registerAgain
    }
}

extension ServiceRegistration {
    // `connectionProblem` is the library's, which says whether osmatesd answers once it is on.
    public func state(connectionProblem: (any Error)?) -> BackgroundServiceState {
        BackgroundServiceState(
            status: status, failure: failure, connectionProblem: connectionProblem.map { Explanation($0) })
    }
}
