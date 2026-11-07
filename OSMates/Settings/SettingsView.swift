import AppKit
import OSMatesInterface
import OSMatesPresentation
import SwiftUI
import UserNotifications

// The app's Settings: OSMatesInterface's panes, with the service's buttons the welcome and the library share, and the
// library's Apps in Agents until Settings > Agents takes them (ADR-0155).
struct SettingsView: View {
    @AppStorage(SettingsPane.storageKey) private var pane = SettingsPane.general
    // The app's scene passes no AgentAppsModel to Settings yet: the library's Apps keep their own.
    @State private var agentApps = AgentAppsModel(
        setup: AgentAppsFactory.setup(
            osmates: Bundle.main.bundleURL.appending(path: "Contents/Helpers/osmates"),
            canRegister: !OSMatesApp.launchAgent.isOnReadOnlyVolume))
    @State private var notificationsAreOff = false

    var body: some View {
        TabView(selection: $pane) {
            tab(.general) {
                GeneralSettingsView(notificationsAreOff: notificationsAreOff) {
                    ServiceRegistrationButtons()
                }
            }
            tab(.agents) {
                AppsView(followsLibrarySearch: false)
                    .environment(agentApps)
                    .frame(minHeight: 320, idealHeight: 420)
            }
            tab(.commandLine) { CommandLineSettingsView() }
            tab(.remote) { RemoteSettingsView() }
            tab(.updates) { UpdatesSettingsView() }
            tab(.privacy) { PrivacySettingsView(privacyPolicy: HelpCommands.privacyPolicy) }
        }
        .frame(minWidth: SettingsPane.minimumWidth, idealWidth: SettingsPane.idealWidth)
        .task { await readNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await readNotifications() }
        }
    }

    private func tab<Content: View>(
        _ pane: SettingsPane, @ViewBuilder content: @escaping () -> Content
    ) -> some TabContent<SettingsPane> {
        Tab(pane.title, systemImage: pane.symbolName, value: pane, content: content)
    }

    // Only the state macOS keeps: the person turns notifications on in System Settings, which no link opens.
    private func readNotifications() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationsAreOff = settings.authorizationStatus == .denied
    }
}
