import AppKit
import OSMatesContracts
import OSMatesInterface
import OSMatesPresentation
import SwiftUI
import UserNotifications

// The app's Settings: OSMatesInterface's window, with the site's terms and the service's buttons the welcome and the
// library share (ADR-0155, ADR-0217, ADR-0232).
struct SettingsView: View {
    // `osmates://account` and its sign-in.
    static let links = AccountLink.settings.url.absoluteString

    @Environment(SettingsNavigation.self) private var settings
    @Environment(AccountModel.self) private var account: AccountModel?
    @Environment(\.openWindow) private var openWindow
    @State private var notificationsAreOff = false

    var body: some View {
        SettingsWindowView(
            notificationsAreOff: notificationsAreOff, licenseAgreement: HelpCommands.termsOfService,
            privacyPolicy: HelpCommands.privacyPolicy
        )
        .task { await readNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await readNotifications() }
        }
        // Otherwise SwiftUI hands its links to the library window, which comes forward instead (ADR-0218).
        .handlesExternalEvents(preferring: [Self.links], allowing: [Self.links])
        .onOpenURL { url in
            if let link = AccountLink(url) {
                settings.open(link, account: account, with: openWindow)
            }
        }
        .performsBackgroundServiceActions()
    }

    // Only the state macOS keeps: the person turns notifications on in System Settings, which no link opens.
    private func readNotifications() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationsAreOff = settings.authorizationStatus == .denied
    }
}

extension SettingsNavigation {
    func open(_ link: AccountLink, account: AccountModel?, with openWindow: OpenWindowAction) {
        showAccount(signingIn: link == .signIn, with: openWindow)
        if link == .signIn, let account {
            Task { await account.signIn() }
        }
    }
}
