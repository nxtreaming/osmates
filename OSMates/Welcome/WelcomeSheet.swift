import AppKit
import OSMatesInterface
import SwiftUI

// The welcome with what only the app has: the service's buttons, the beta's connection, the site's links and Settings
// > Agents, which its Connect an Agent… opens. `.form` is a fixed 470 x 400 sheet, so the welcome takes its own size
// (ADR-0106, probe P5).
struct WelcomeSheet: View {
    @Environment(\.openSettings) private var openSettings
    let chooseAnotherSystem: () -> Void

    var body: some View {
        WelcomeView(
            icon: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath),
            links: WelcomeLinks(privacyPolicy: HelpCommands.privacyPolicy, termsOfService: HelpCommands.termsOfService),
            chooseAnotherSystem: chooseAnotherSystem,
            connectAgent: {
                UserDefaults.standard.set(SettingsPane.agents.rawValue, forKey: SettingsPane.storageKey)
                openSettings()
            }
        ) {
            ServiceRegistrationButtons()
        } betaConnection: { beta in
            OSMatesInterface.BetaConnectionView(model: beta, identifier: "welcome.beta")
        }
        .presentationSizing(.fitted)
    }
}
