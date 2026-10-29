import OSMatesPresentation
import SwiftUI

// Replaces the default item, which leads nowhere without a help book (ADR-0087, ADR-0092).
struct HelpCommands: Commands {
    static let documentation = URL(string: "https://osmates.com/docs") ?? URL(filePath: "/")
    static let knownIssues = URL(string: "https://osmates.com/docs/known-issues") ?? URL(filePath: "/")
    // The welcome's links (ADR-0106).
    static let agentsGuide = URL(string: "https://osmates.com/docs/agents") ?? URL(filePath: "/")
    static let privacyPolicy = URL(string: "https://osmates.com/privacy") ?? URL(filePath: "/")
    static let termsOfService = URL(string: "https://osmates.com/terms") ?? URL(filePath: "/")

    let requests: WindowRequests
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("OSMates Help") { openURL(Self.documentation) }
            Button("Welcome to OSMates") {
                openWindow(id: OSMatesApp.libraryWindow)
                requests.requestWelcome()
            }
            Divider()
            Button("Known Issues") { openURL(Self.knownIssues) }
            Button("Collect Diagnostics…") {
                openWindow(id: OSMatesApp.libraryWindow)
                requests.requestDiagnostics()
            }
            Divider()
            Button("Acknowledgments") { openWindow(id: AcknowledgmentsWindow.id) }
        }
    }
}
