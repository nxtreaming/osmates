import Foundation
import OSMatesDomain

// A clean account's agent, which macOS knows nothing about yet, reads as not registered (ADR-0106).
public enum LaunchAgentStatus: Hashable, Sendable, CustomStringConvertible {
    case notRegistered
    case enabled
    case requiresApproval

    public var description: String {
        switch self {
        case .notRegistered: "not registered"
        case .enabled: "enabled"
        case .requiresApproval: "waiting for approval in Login Items"
        }
    }
}

public enum LaunchAgentError: LocalizedError, Hashable, Sendable, CustomStringConvertible {
    // launchd still removes the job an unregister ended (ADR-0093 point 9).
    case alreadyRegistered
    case requiresApproval
    case readOnlyVolume
    // The app's bundle lacks osmatesd's property list.
    case missingFromApp
    case failed(String)

    // `--register-daemon` says what the app says (ADR-0106).
    public var description: String {
        switch self {
        case .alreadyRegistered:
            "macOS still had osmatesd's earlier registration."
        case .requiresApproval:
            BackgroundServiceProblem.waitingForApproval.explanation.description
        case .readOnlyVolume:
            BackgroundServiceProblem.readOnlyVolume.explanation.description
        case .missingFromApp:
            BackgroundServiceProblem.missingFromApp.explanation.description
        case .failed(let reason):
            reason
        }
    }

    public var errorDescription: String? { description }
}

// osmatesd's LaunchAgent as the app registers it (ADR-0083, ADR-0093 point 9).
public protocol LaunchAgentControl: Sendable {
    var status: LaunchAgentStatus { get }
    // Throws `requiresApproval` also when the registration was made and waits for approval in Login Items.
    func register() throws
    func unregister() async throws
    // The signature of the build that registered it last; nil when this app recorded none.
    var registeredBuild: String? { get }
    func recordRegistration(by build: String)
}

extension LaunchAgentControl {
    // A registration that waits for approval is this build's too: macOS holds it in Login Items (ADR-0106).
    public func register(recording build: String?) throws {
        do {
            try register()
        } catch LaunchAgentError.requiresApproval {
            if let build { recordRegistration(by: build) }
            throw LaunchAgentError.requiresApproval
        }
        if let build { recordRegistration(by: build) }
    }

    // launchd may still remove the job an unregister ended, and macOS refuses a registration until it has (ADR-0093
    // point 9).
    public func register(recording build: String?, retrying retry: (every: Duration, within: Duration)) async throws {
        let deadline = ContinuousClock.now + retry.within
        while true {
            do {
                return try register(recording: build)
            } catch LaunchAgentError.alreadyRegistered where ContinuousClock.now < deadline {
                try await Task.sleep(for: retry.every)
            }
        }
    }
}

// Why osmatesd does not run for the app, worded once for the welcome, the library, Settings and `--register-daemon`
// (ADR-0104, ADR-0106). Not registered is no problem: Register is the person's choice.
public enum BackgroundServiceProblem: Hashable, Sendable {
    case readOnlyVolume
    case waitingForApproval
    case missingFromApp
    case failed(String)

    // A read-only volume whatever the status: osmatesd would run from a place that goes away (ADR-0083 point 9).
    public init?(status: LaunchAgentStatus, isOnReadOnlyVolume: Bool, failure: LaunchAgentError?) {
        if isOnReadOnlyVolume {
            self = .readOnlyVolume
            return
        }
        guard status != .enabled else { return nil }
        switch failure {
        case .missingFromApp?:
            self = .missingFromApp
        case .requiresApproval?:
            self = .waitingForApproval
        case .failed(let reason)? where status != .requiresApproval:
            self = .failed(reason)
        case .alreadyRegistered? where status == .notRegistered:
            self = .failed(LaunchAgentError.alreadyRegistered.description)
        default:
            guard status == .requiresApproval else { return nil }
            self = .waitingForApproval
        }
    }

    public var explanation: Explanation {
        switch self {
        case .readOnlyVolume:
            Explanation(
                problem:
                    "OSMates is open from a disk image or a temporary copy, so it can't run its background service.",
                suggestion: "Move OSMates to the Applications folder and open it from there.")
        case .waitingForApproval:
            Explanation(
                problem: "macOS doesn't let OSMates' background service run.",
                suggestion: "Turn on OSMates in System Settings > General > Login Items & Extensions.",
                actions: [.openLoginItems])
        case .missingFromApp:
            Explanation(
                problem: "This copy of OSMates lacks its background service.", suggestion: "Download OSMates again.")
        case .failed(let reason):
            Explanation(problem: "macOS didn't register OSMates' background service: \(reason)")
        }
    }

    // An App Intent's words, as `init?` stays nil for a service only the person registers (ADR-0180).
    public static let notRegistered = Explanation(
        problem: "OSMates' background service isn't on.", suggestion: "Open OSMates to turn it on.")

    // An App Intent in a launch that registers, unregisters or finishes an update, which quits once it is done.
    public static let changing = Explanation(
        problem: "OSMates is changing its background service.", suggestion: "Run the shortcut again in a moment.",
        kind: .temporary)
}
