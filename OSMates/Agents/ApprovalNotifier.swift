import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import UserNotifications
import os

// In front means OSMates is active with the Agent Question window on screen. A question that comes while OSMates is
// active otherwise opens its link, which opens or restores the window. While OSMates is not active, the link opens the
// window without activating OSMates, so it waits in front of OSMates' own windows behind the person's app; the Dock
// icon bounces once and a notification whose only action is Don't Allow posts, and a click on it opens the question's
// link in this copy. Whenever OSMates becomes active while a question waits, its window comes forward, so switching to
// OSMates shows it with notifications off too. Only the window allows, and it shows why a Don't Allow from the
// notification was not taken (ADR-0077 point 7, ADR-0111, ADR-0155 point 11). It goes to its machine's thread, or the
// agents' (ADR-0110 point 10). A paired Mac's question does the same through that Mac's link (ADR-0151 point 7).
@MainActor
final class ApprovalNotifier {
    nonisolated static let identifier = "approval"
    static let category = UNNotificationCategory(
        identifier: identifier,
        actions: [UNNotificationAction(identifier: deny, title: String(localized: "Don’t Allow"), options: [])],
        intentIdentifiers: [], options: [.hiddenPreviewsShowTitle])
    static let deny = "deny"

    weak var questions: AgentQuestions?
    var isInFront: @MainActor () -> Bool = { false }
    private let posts: NotificationPosts
    private let logger = Logger(subsystem: "com.osmates.OSMates", category: "notifications")

    init(authorization: NotificationAuthorization) {
        posts = NotificationPosts(retryingAfter: NotificationRequests.retry) { await authorization.ask() }
    }

    static func thread(of question: ApprovalRequest) -> String {
        if case .machine(let machine) = question.subject.target { "machine-\(machine)" } else { "agents" }
    }

    func announce(_ question: ApprovalRequest, on mac: RemoteDeviceID, named name: String) {
        let link = RemoteApprovalLink(mac: mac, question: question.id)
        announce(
            question, link: link.url,
            title: String(localized: "\(AgentWords.name(question.client)) asks for permission on “\(name)”"),
            thread: mac.description, info: ["approval": question.id.description, "mac": mac.description])
    }

    func announce(_ question: ApprovalRequest) {
        announce(
            question, link: question.id.url,
            title: String(localized: "\(AgentWords.name(question.client)) asks for permission"),
            thread: Self.thread(of: question), info: ["approval": question.id.description])
    }

    private func announce(
        _ question: ApprovalRequest, link: URL, title: String, thread: String, info: [String: String]
    ) {
        if isInFront() {
            return
        }
        if NSApp.isActive {
            AppLinkOpener.open(link, in: Bundle.main.bundleURL)
            return
        }
        AppLinkOpener.open(link, in: Bundle.main.bundleURL, activating: false)
        NSApp.requestUserAttention(.informationalRequest)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = AgentWords.summary(question.subject)
        content.threadIdentifier = thread
        content.interruptionLevel = .active
        content.categoryIdentifier = Self.identifier
        content.userInfo = info
        let request = UNNotificationRequest(identifier: question.id.description, content: content, trigger: nil)
        #if DEBUG
            NoticeLog.write("post", id: request.identifier, content: request.content, actions: Self.category.actions)
        #endif
        NotificationRequests.post(request, in: posts, logger: logger)
    }

    // The window brings itself in front when it shows; closed, minimized or wholly covered, its link brings it back.
    func appBecameActive() {
        guard let questions, let waiting = questions.current, !questions.isOnScreen else { return }
        AppLinkOpener.open(waiting.link, in: Bundle.main.bundleURL)
    }

    func withdraw(_ id: ApprovalID) {
        posts.withdraw(id.description)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [id.description])
        center.removePendingNotificationRequests(withIdentifiers: [id.description])
    }

    // A click opens the question; Don't Allow answers it, and one osmatesd or the paired Mac did not take opens the
    // question with why.
    func respond(to action: String, info: [String: String]) {
        guard let text = info["approval"], let id = ApprovalID(text) else { return }
        let link: URL
        if let mac = info["mac"] {
            guard let mac = RemoteDeviceID(mac) else { return }
            link = RemoteApprovalLink(mac: mac, question: id).url
        } else {
            link = id.url
        }
        guard action == Self.deny else { return open(link) }
        Task {
            guard let questions, await !questions.deny(link) else { return }
            open(link)
        }
    }

    private func open(_ link: URL) {
        NSApp.unhide(nil)
        AppLinkOpener.open(link, in: Bundle.main.bundleURL)
    }
}
