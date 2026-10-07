import ServiceManagement

/// Registers the daemon's LaunchAgent, whose property list lives in the app's `Contents/Library/LaunchAgents`.
///
/// Must be used from the app itself: `SMAppService` looks the property list up in the calling app's bundle.
public struct LaunchAgentRegistration: Sendable {
    public enum Status: Sendable {
        case notRegistered
        case enabled
        case requiresApproval
        case notFound
    }

    private let plistName: String

    public init(plistName: String) {
        self.plistName = plistName
    }

    private var service: SMAppService {
        SMAppService.agent(plistName: plistName)
    }

    public var status: Status {
        switch service.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        default: .notRegistered
        }
    }

    public func register() throws {
        try service.register()
    }

    public func unregister() async throws {
        try await service.unregister()
    }

    /// Opens Login Items settings, where the user approves the agent when `status` is `.requiresApproval`.
    public func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

extension LaunchAgentRegistration.Status: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notRegistered: "not registered"
        case .enabled: "enabled"
        case .requiresApproval: "waiting for approval in Login Items"
        case .notFound: "missing from the app bundle"
        }
    }
}
