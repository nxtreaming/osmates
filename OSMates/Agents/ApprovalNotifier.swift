import AppKit
import OSMatesDomain
import OSMatesPresentation
import UserNotifications

// While OSMates is not in front, a question bounces its Dock icon once and posts a notification whose only action is
// Don't Allow; a click on it brings the question's sheet forward. Only the sheet allows (ADR-0077 point 7).
@MainActor
final class ApprovalNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let category = "approval"
    static let deny = "deny"

    weak var approvals: ApprovalModel?
    private var hasAsked = false

    func announce(_ question: ApprovalRequest) {
        guard !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(AgentText.name(question.client)) asks for permission")
        content.body = AgentText.summary(question.subject)
        content.categoryIdentifier = Self.category
        content.userInfo = ["approval": question.id.description]
        let request = UNNotificationRequest(identifier: question.id.description, content: content, trigger: nil)
        let firstTime = !hasAsked
        hasAsked = true
        Task {
            if firstTime {
                center.setNotificationCategories([
                    UNNotificationCategory(
                        identifier: Self.category,
                        actions: [
                            UNNotificationAction(
                                identifier: Self.deny, title: String(localized: "Don’t Allow"), options: [])
                        ],
                        intentIdentifiers: [])
                ])
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
            try? await center.add(request)
        }
    }

    func withdraw(_ id: ApprovalID) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [id.description])
        center.removePendingNotificationRequests(withIdentifiers: [id.description])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let text = response.notification.request.content.userInfo["approval"] as? String,
            let id = ApprovalID(text)
        else { return }
        let action = response.actionIdentifier
        await MainActor.run {
            guard let approvals else { return }
            if action == Self.deny {
                Task { try? await approvals.answer(id, with: .deny) }
            } else {
                approvals.show(id)
                NSApp.activate()
            }
        }
    }

    // In front, the sheet is what shows.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        []
    }
}
