import OSMatesPresentation
import SwiftUI

struct UpdateCommands: Commands {
    let updater: SoftwareUpdater

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { updater.checkForUpdates() }
                .badge(updater.available == nil ? nil : Text("1 update"))
                .disabled(!updater.canCheckForUpdates)
        }
    }
}
