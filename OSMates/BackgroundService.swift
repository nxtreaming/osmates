import Foundation
import OSMatesApplication
import OSMatesPlatform
import Observation

// osmatesd's LaunchAgent, which the app registers so that machines run without it (ADR-0005).
@Observable
final class BackgroundService {
    private(set) var registration: LaunchAgentStatus
    private(set) var failure: String?
    private let launchAgent: LaunchAgentRegistration

    init(launchAgent: LaunchAgentRegistration) {
        self.launchAgent = launchAgent
        registration = launchAgent.status
    }

    var isEnabled: Bool {
        registration == .enabled
    }

    var isOnReadOnlyVolume: Bool {
        launchAgent.isOnReadOnlyVolume
    }

    static let moveToApplications = String(
        localized: "Move OSMates to the Applications folder and open it from there, to register its background service."
    )

    func refresh() {
        registration = launchAgent.status
    }

    func register() {
        do {
            try launchAgent.register()
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        refresh()
    }

    func unregister() async {
        do {
            try await launchAgent.unregister()
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        refresh()
    }

    func openLoginItemsSettings() {
        launchAgent.openLoginItemsSettings()
    }
}
