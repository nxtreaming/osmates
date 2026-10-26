import SwiftUI

// Replaces the default item, which leads nowhere without a help book (ADR-0087).
struct HelpCommands: Commands {
    static let documentation = URL(string: "https://osmates.com/docs") ?? URL(filePath: "/")

    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("OSMates Help") { openURL(Self.documentation) }
            Divider()
            Button("Acknowledgments") { openWindow(id: AcknowledgmentsWindow.id) }
        }
    }
}
