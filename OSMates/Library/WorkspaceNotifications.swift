import AppKit
import OSMatesPresentation
import UserNotifications

// A notification for each workspace diff OSMates took at a machine's stop, whose action shows the patch in Finder
// (ADR-0082). macOS asks the person once, at the first.
@MainActor
final class WorkspaceNotifications {
    nonisolated static let identifier = "workspace-diff"
    static let category = UNNotificationCategory(
        identifier: identifier,
        actions: [UNNotificationAction(identifier: "show-in-finder", title: String(localized: "Show in Finder"))],
        intentIdentifiers: [])
    private var isAuthorized: Bool?

    func post(_ notice: LibraryModel.DiffNotice) {
        Task {
            let center = UNUserNotificationCenter.current()
            if isAuthorized == nil {
                isAuthorized = (try? await center.requestAuthorization(options: [.alert])) ?? false
            }
            guard isAuthorized == true else { return }
            let content = UNMutableNotificationContent()
            content.title = notice.machine
            content.body = String(
                localized:
                    "\(notice.changes) files changed, \(notice.returnPaths) of them return paths. The diff was taken as the machine stopped."
            )
            content.categoryIdentifier = Self.identifier
            content.userInfo = ["path": notice.patchPath]
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    // The action and a click on the notification both show the patch.
    func respond(info: [String: String]) {
        guard let path = info["path"] else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)])
    }
}
