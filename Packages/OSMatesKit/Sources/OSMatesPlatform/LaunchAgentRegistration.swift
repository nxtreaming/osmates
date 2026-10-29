import Foundation
import OSMatesApplication
import ServiceManagement

// osmatesd's LaunchAgent. Only the app uses it: SMAppService looks the property list up in the caller's bundle. The app
// records the build that registered it, which an update registers again (ADR-0093 point 9).
public struct LaunchAgentRegistration: LaunchAgentControl {
    static let registeredBuildKey = "RegisteredDaemonBuild"
    // Where SMAppService.agent(plistName:) looks for the property list in the app's bundle.
    static let agentsFolder = "Contents/Library/LaunchAgents"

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

    public var status: LaunchAgentStatus {
        Self.status(of: service.status)
    }

    // notFound is both an agent never registered, as on a clean account, and a property list the bundle lacks, which
    // `register()` tells apart (ADR-0106).
    static func status(of status: SMAppService.Status) -> LaunchAgentStatus {
        switch status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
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

    static func hasPropertyList(_ name: String, in bundle: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: bundle.appending(path: "\(agentsFolder)/\(name)").path(percentEncoded: false))
    }

    // launchd may still remove the job an unregister ended, which the caller retries (ADR-0093 point 9).
    public func register() throws {
        if isOnReadOnlyVolume {
            throw LaunchAgentError.readOnlyVolume
        }
        // SMAppService fails a missing property list in its own error domain, not with kSMErrorJobPlistNotFound.
        guard Self.hasPropertyList(plistName, in: bundleURL) else {
            throw LaunchAgentError.missingFromApp
        }
        var failure: NSError?
        do {
            try service.register()
        } catch {
            failure = error as NSError
        }
        if let error = Self.error(registering: failure, then: status) {
            throw error
        }
    }

    // A registration macOS made can still wait for the person, as one they turned off in Login Items does.
    static func error(registering failure: NSError?, then status: LaunchAgentStatus) -> LaunchAgentError? {
        if let failure, failure.domain == SMAppServiceErrorDomain, failure.code == kSMErrorAlreadyRegistered {
            return .alreadyRegistered
        }
        if status == .requiresApproval {
            return .requiresApproval
        }
        guard let failure else { return nil }
        if failure.domain == SMAppServiceErrorDomain, failure.code == kSMErrorLaunchDeniedByUser {
            return .requiresApproval
        }
        if failure.domain == SMAppServiceErrorDomain, failure.code == kSMErrorJobPlistNotFound {
            return .missingFromApp
        }
        return .failed(failure.localizedDescription)
    }

    public var registeredBuild: String? {
        UserDefaults.standard.string(forKey: Self.registeredBuildKey)
    }

    public func recordRegistration(by build: String) {
        UserDefaults.standard.set(build, forKey: Self.registeredBuildKey)
    }

    public func unregister() async throws {
        try await service.unregister()
    }

    public func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
