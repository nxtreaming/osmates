import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// Replaces the default item, which leads nowhere without a help book (ADR-0087, ADR-0092).
struct HelpCommands: Commands {
    static let knownIssues = URL(string: "https://osmates.com/docs/known-issues") ?? URL(filePath: "/")
    // The welcome's and Settings > Privacy's links (ADR-0236).
    static let privacyPolicy = URL(string: "https://osmates.com/privacy") ?? URL(filePath: "/")
    static let termsOfService = URL(string: "https://osmates.com/terms") ?? URL(filePath: "/")

    let welcome: WelcomeWindowModel
    let requests: WindowRequests
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("OSMates Help") { openURL(HelpLinks.guide) }
            // Every page of this build in its live state (ADR-0236 point 14).
            Button("Welcome to OSMates") { welcome.open(.help, with: openWindow) }
            Button("Why OSMates") { openURL(HelpLinks.whyOSMates) }
            Divider()
            Button("Known Issues") { openURL(Self.knownIssues) }
            Button("Ask a Question…") { openURL(HelpLinks.questions) }
            Button("Report a Problem…") { openURL(HelpLinks.reportProblem) }
            Button("Collect Diagnostics…") {
                openWindow(id: OSMatesApp.libraryWindow)
                requests.requestDiagnostics()
            }
            Divider()
            Button("Acknowledgments") { openWindow(id: AcknowledgmentsWindow.id) }
        }
    }
}
