import Foundation
import OSMatesPlatform
import Observation

// osmatesd's LaunchAgent, which the app registers so that machines run without it (ADR-0005).
@Observable
final class BackgroundService {
    private(set) var registration: LaunchAgentRegistration.Status
    private(set) var failure: String?
    private let launchAgent: LaunchAgentRegistration

    init(launchAgent: LaunchAgentRegistration) {
        self.launchAgent = launchAgent
        registration = launchAgent.status
    }

    var isEnabled: Bool {
        registration == .enabled
    }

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
