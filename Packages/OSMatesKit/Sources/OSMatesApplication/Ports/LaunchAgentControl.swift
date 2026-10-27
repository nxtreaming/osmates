import Foundation

public enum LaunchAgentStatus: Hashable, Sendable, CustomStringConvertible {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound

    public var description: String {
        switch self {
        case .notRegistered: "not registered"
        case .enabled: "enabled"
        case .requiresApproval: "waiting for approval in Login Items"
        case .notFound: "missing from the app bundle"
        }
    }
}

public enum LaunchAgentError: LocalizedError, Hashable, Sendable, CustomStringConvertible {
    // launchd still removes the job an unregister ended (ADR-0093 point 9).
    case alreadyRegistered
    case requiresApproval
    case readOnlyVolume(String)
    case failed(String)

    public var description: String {
        switch self {
        case .alreadyRegistered:
            "macOS still had osmatesd's earlier registration."
        case .requiresApproval:
            "osmatesd waits for your approval in System Settings > General > Login Items & Extensions."
        case .readOnlyVolume(let app):
            "\(app) is on a read-only volume, a disk image or where macOS runs a downloaded app that was not moved "
                + "with Finder, so osmatesd would run from a place that goes away. Move OSMates to the Applications "
                + "folder and open it from there."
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
