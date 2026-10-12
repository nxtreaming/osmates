import SwiftUI

// Settings has panes, so that later items add theirs beside General.
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettingsView()
            }
        }
        .frame(width: 480)
    }
}
