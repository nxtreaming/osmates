import OSMatesInterface
import SwiftUI

// What the Settings scene gave, Settings… ⌘, in the App menu, and the window's Back ⌘[ and Forward ⌘] at the top of
// View, as System Settings has them (ADR-0218).
struct SettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.settingsHistory) private var history

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { openWindow(id: SettingsNavigation.windowID) }
                .keyboardShortcut(",")
        }
        // Ahead of the toolbar's group, so above the library's Overview and Snapshots, which come before the sidebar's.
        CommandGroup(before: .toolbar) {
            Button("Back") { history?.back?() }
                .keyboardShortcut("[")
                .disabled(history?.back == nil)
            Button("Forward") { history?.forward?() }
                .keyboardShortcut("]")
                .disabled(history?.forward == nil)
            Divider()
        }
    }
}
