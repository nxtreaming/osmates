import AppKit
import OSMatesInterface
import SwiftUI

// The welcome with what only the app has: the site's links and Settings > Agents, which its Connect an Agent… opens;
// the library performs the service's buttons (ADR-0232). `.form` is a fixed 470 x 400 sheet, so the welcome takes its
// own size (ADR-0106).
struct WelcomeSheet: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(SettingsNavigation.self) private var settings
    let chooseAnotherSystem: () -> Void

    var body: some View {
        WelcomeView(
            icon: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath),
            links: WelcomeLinks(privacyPolicy: HelpCommands.privacyPolicy, termsOfService: HelpCommands.termsOfService),
            chooseAnotherSystem: chooseAnotherSystem,
            connectAgent: { settings.show(.agentApps, with: openWindow) }
        )
        .presentationSizing(.fitted)
    }
}
