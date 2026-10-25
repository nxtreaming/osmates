import Foundation
import ServiceManagement

// osmatesd's LaunchAgent. Only the app uses it: SMAppService looks the property list up in the caller's bundle.
public struct LaunchAgentRegistration: Sendable {
    public enum Status: Sendable {
        case notRegistered
        case enabled
        case requiresApproval
        case notFound
    }

    public enum RegistrationError: LocalizedError, CustomStringConvertible {
        case readOnlyVolume(URL)

        public var description: String {
            switch self {
            case .readOnlyVolume(let app):
                "\(app.path) is on a read-only volume, a disk image or where macOS runs a downloaded app that was "
                    + "not moved with Finder, so osmatesd would run from a place that goes away. Move OSMates to the "
                    + "Applications folder and open it from there."
            }
        }

        public var errorDescription: String? { description }
    }

    private let plistName: String
    private let bundleURL: URL

    public init(plistName: String) {
        self.init(plistName: plistName, bundleURL: Bundle.main.bundleURL)
    }

    init(plistName: String, bundleURL: URL) {
        self.plistName = plistName
        self.bundleURL = bundleURL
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

    // A mounted disk image or a translocated app: osmatesd would run from a place that goes away (ADR-0083).
    public var isOnReadOnlyVolume: Bool {
        Self.isOnReadOnlyVolume(bundleURL)
    }

    static func isOnReadOnlyVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
    }

    public func register() throws {
        if isOnReadOnlyVolume {
            throw RegistrationError.readOnlyVolume(bundleURL)
        }
        try service.register()
    }

    public func unregister() async throws {
        try await service.unregister()
    }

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
