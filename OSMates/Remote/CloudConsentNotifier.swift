import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import UserNotifications
import os

// A cloud client that waits for the person's approval on this Mac: with OSMates active its link opens the window at
// once; otherwise a notification with no action shows, and a click opens the link. Only the window allows (ADR-0194).
@MainActor
final class CloudConsentNotifier {
    nonisolated static let identifier = "cloud-client"
    static let category = UNNotificationCategory(
        identifier: identifier, actions: [], intentIdentifiers: [], options: [.hiddenPreviewsShowTitle])

    private let posts: NotificationPosts
    private let logger = Logger(subsystem: "com.osmates.OSMates", category: "notifications")

    init(authorization: NotificationAuthorization) {
        posts = NotificationPosts(retryingAfter: NotificationRequests.retry) { await authorization.ask() }
    }

    func announce(_ consent: CloudConsent) {
        if NSApp.isActive {
            open(consent.id.url)
            return
        }
        NSApp.requestUserAttention(.informationalRequest)
        let content = UNMutableNotificationContent()
        content.title = CloudConsentView.title(of: consent)
        content.body = String(localized: "Its codes go to \(consent.client.redirectHost). Allow it in OSMates.")
        content.threadIdentifier = Self.identifier
        content.interruptionLevel = .active
        content.categoryIdentifier = Self.identifier
        content.userInfo = ["consent": consent.id.description]
        let request = UNNotificationRequest(identifier: consent.id.description, content: content, trigger: nil)
        NotificationRequests.post(request, in: posts, logger: logger)
    }

    func withdraw(_ id: CloudConsentID) {
        posts.withdraw(id.description)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [id.description])
        center.removePendingNotificationRequests(withIdentifiers: [id.description])
    }

    func respond(info: [String: String]) {
        guard let id = info["consent"].flatMap(CloudConsentID.init) else { return }
        open(id.url)
    }

    private func open(_ link: URL) {
        NSApp.unhide(nil)
        AppLinkOpener.open(link, in: Bundle.main.bundleURL)
    }
}
