import Foundation
import UserNotifications

// The app's one delegate of the notification center, which has a single one, and its categories, which it replaces
// as a set: agents' questions (ADR-0077), workspace diffs taken at a stop (ADR-0082) and updates (ADR-0093).
@MainActor
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    let approvals = ApprovalNotifier()
    let diffs = WorkspaceNotifications()
    let update = UpdateNotifications()

    override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([
            ApprovalNotifier.category, WorkspaceNotifications.category, UpdateNotifications.category,
        ])
        center.delegate = self
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        let category = content.categoryIdentifier
        let action = response.actionIdentifier
        let info = content.userInfo.reduce(into: [String: String]()) { info, entry in
            if let key = entry.key as? String, let value = entry.value as? String { info[key] = value }
        }
        await MainActor.run {
            switch category {
            case ApprovalNotifier.identifier: approvals.respond(to: action, info: info)
            case WorkspaceNotifications.identifier: diffs.respond(info: info)
            case UpdateNotifications.identifier: update.respond(info: info)
            default: break
            }
        }
    }

    // In front, an agent's question shows as its sheet; a diff shows as a banner still.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let category = notification.request.content.categoryIdentifier
        return category == WorkspaceNotifications.identifier || category == UpdateNotifications.identifier
            ? [.banner, .list] : []
    }
}
