import AppKit
import OSMatesDomain
import UserNotifications

// The app's one delegate of the notification center, which has a single one, and its categories, which it replaces
// as a set: agents' questions (ADR-0077), workspace diffs taken at a stop (ADR-0082), updates (ADR-0093) and
// osmatesd's notices (ADR-0110). They share one request for permission.
@MainActor
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    let authorization = NotificationAuthorization()
    let approvals: ApprovalNotifier
    let diffs = WorkspaceNotifications()
    let update: UpdateNotifications
    let notices: NoticeNotifications

    override init() {
        approvals = ApprovalNotifier(authorization: authorization)
        update = UpdateNotifications(authorization: authorization)
        notices = NoticeNotifications(authorization: authorization, diffs: diffs)
        super.init()
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories(
            Set([ApprovalNotifier.category, WorkspaceNotifications.category, UpdateNotifications.category])
                .union(NoticeNotifications.categories))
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
        await respond(category: category, action: action, info: info)
    }

    private func respond(category: String, action: String, info: [String: String]) {
        switch category {
        case ApprovalNotifier.identifier: approvals.respond(to: action, info: info)
        case WorkspaceNotifications.identifier: diffs.respond(info: info)
        case UpdateNotifications.identifier: update.respond(info: info)
        // Its own task: an action may wait for the library to load.
        case _ where Notice.categories.contains(category):
            Task { await notices.respond(action: action, info: info) }
        default: break
        }
    }

    // With the library in front, an agent's question shows as its sheet (ADR-0111); a creation stays in the list, which
    // the library shows; a hang, a diff and an update show as banners, and the volume with its sound.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let request = notification.request
        switch request.content.categoryIdentifier {
        case ApprovalNotifier.identifier:
            let inFront = await MainActor.run { approvals.isInFront() }
            return inFront ? [] : [.banner, .list]
        case WorkspaceNotifications.identifier, UpdateNotifications.identifier: return [.banner, .list]
        default:
            let id = NoticeID(rawValue: request.identifier)
            if id == .room { return [.banner, .list, .sound] }
            return id.isHang ? [.banner, .list] : [.list]
        }
    }
}
