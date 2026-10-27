import AppKit
import OSMatesPresentation
import SwiftUI

// CFBundleVersion equals the version, so the panel leaves the build out (ADR-0092).
struct AboutCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About OSMates") {
                let version = Bundle.main.releaseVersion
                NSApp.orderFrontStandardAboutPanel(options: [
                    .version: "",
                    .applicationVersion: Bundle.main.releaseStage == .beta
                        ? String(localized: "Version \(version) beta") : version,
                ])
            }
        }
    }
}
