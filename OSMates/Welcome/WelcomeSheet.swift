import AppKit
import OSMatesInterface
import SwiftUI

// The welcome with what only the app has: the service's buttons, the beta's connection and the site's links. `.form`
// is a fixed 470 x 400 sheet, so the welcome takes its own size (ADR-0106, probe P5).
struct WelcomeSheet: View {
    let chooseAnotherSystem: () -> Void

    var body: some View {
        WelcomeView(
            icon: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath),
            links: WelcomeLinks(
                agentsGuide: HelpCommands.agentsGuide, privacyPolicy: HelpCommands.privacyPolicy,
                termsOfService: HelpCommands.termsOfService),
            chooseAnotherSystem: chooseAnotherSystem
        ) {
            ServiceRegistrationButtons()
        } betaConnection: { beta in
            BetaConnectionView(model: beta, identifier: "welcome.beta")
        }
        .presentationSizing(.fitted)
    }
}
