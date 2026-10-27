import SwiftUI

struct SettingsView: View {
    @AppStorage(SettingsPane.storageKey) private var pane = SettingsPane.general

    var body: some View {
        TabView(selection: $pane) {
            Tab("General", systemImage: "gearshape", value: .general) {
                GeneralSettingsView()
            }
            Tab("Agents", systemImage: "person.badge.key", value: .agents) {
                AgentsSettingsView()
            }
            Tab("Updates", systemImage: "arrow.down.circle", value: .updates) {
                UpdatesSettingsView()
            }
            Tab("License", systemImage: "checkmark.seal", value: .license) {
                LicenseSettingsView()
            }
        }
        .frame(width: 480)
    }
}
