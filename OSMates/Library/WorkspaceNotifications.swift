import AppKit
import OSMatesDomain
import UserNotifications

// The category of a workspace diff OSMates took at a machine's stop, whose action shows the patch in Finder
// (ADR-0082). osmatesd decides the notice and NoticeNotifications posts it (ADR-0110).
@MainActor
final class WorkspaceNotifications {
    nonisolated static let identifier = Notice.diffCategory
    static let category = UNNotificationCategory(
        identifier: identifier,
        actions: [UNNotificationAction(identifier: "show-in-finder", title: String(localized: "Show in Finder"))],
        intentIdentifiers: [], options: [.hiddenPreviewsShowTitle])

    // The action and a click on the notification both show the patch.
    func respond(info: [String: String]) {
        guard let path = info["path"] else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)])
    }
}
