import AppKit
import OSMatesInterface
import SwiftUI
import UserNotifications

// The app's Settings: OSMatesInterface's window, with the service's buttons the welcome and the library share and the
// site's terms (ADR-0155, ADR-0217).
struct SettingsView: View {
    @State private var notificationsAreOff = false

    var body: some View {
        SettingsWindowView(
            notificationsAreOff: notificationsAreOff, licenseAgreement: HelpCommands.termsOfService,
            privacyPolicy: HelpCommands.privacyPolicy
        ) {
            ServiceRegistrationButtons()
        }
        .task { await readNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await readNotifications() }
        }
    }

    // Only the state macOS keeps: the person turns notifications on in System Settings, which no link opens.
    private func readNotifications() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationsAreOff = settings.authorizationStatus == .denied
    }
}
