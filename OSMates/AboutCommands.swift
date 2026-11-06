import OSMatesInterface
import SwiftUI

struct AboutCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About OSMates") { AboutPanel.show() }
        }
    }
}
