import SwiftUI

// Settings has panes, so that later items add theirs beside General.
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettingsView()
            }
            Tab("Agents", systemImage: "person.badge.key") {
                AgentsSettingsView()
            }
            Tab("Updates", systemImage: "arrow.down.circle") {
                UpdatesSettingsView()
            }
        }
        .frame(width: 480)
    }
}
