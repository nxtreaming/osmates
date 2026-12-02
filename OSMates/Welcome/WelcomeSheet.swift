import AppKit
import OSMatesInterface
import SwiftUI

// The welcome with what only the app has: the service's buttons, the site's links and Settings > Agents, which its
// Connect an Agent… opens. `.form` is a fixed 470 x 400 sheet, so the welcome takes its own size (ADR-0106).
struct WelcomeSheet: View {
    @Environment(\.openSettings) private var openSettings
    @Environment(SettingsNavigation.self) private var settings
    let chooseAnotherSystem: () -> Void

    var body: some View {
        WelcomeView(
            icon: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath),
            links: WelcomeLinks(privacyPolicy: HelpCommands.privacyPolicy, termsOfService: HelpCommands.termsOfService),
            chooseAnotherSystem: chooseAnotherSystem,
            connectAgent: { settings.show(.agentApps, with: openSettings) }
        ) {
            ServiceRegistrationButtons()
        }
        .presentationSizing(.fitted)
    }
}
