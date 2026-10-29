import AppKit
import OSMatesPlatform
import OSMatesPresentation
import UserNotifications

// The update's notifications: a call to finish it unless the library is in front, whose action opens the library with
// the sheet, and a machine that came back from its disk or did not come back (ADR-0093 points 5 and 17, ADR-0111).
@MainActor
final class UpdateNotifications {
    nonisolated static let identifier = "update"
    nonisolated static let finishAction = "finish-update"
    static let category = UNNotificationCategory(
        identifier: identifier,
        actions: [UNNotificationAction(identifier: finishAction, title: String(localized: "Finish Update…"))],
        intentIdentifiers: [], options: [.hiddenPreviewsShowTitle])
    private let authorization: NotificationAuthorization

    init(authorization: NotificationAuthorization) {
        self.authorization = authorization
    }

    func askToFinish() {
        post(
            title: String(localized: "Finish Updating OSMates"),
            body: String(localized: "Machines or jobs still run in the earlier OSMates. Choose what happens to them."),
            info: ["finish": "1"])
    }

    func announce(_ problem: UpdateModel.Problem) {
        post(title: problem.machine, body: problem.detail, info: [:])
    }

    private func post(title: String, body: String, info: [String: String]) {
        Task {
            await authorization.ask()
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.interruptionLevel = .active
            content.categoryIdentifier = Self.identifier
            content.userInfo = info
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    // The action and a click on the call to finish both open the library with the sheet, in this copy (ADR-0111).
    func respond(info: [String: String]) {
        guard info["finish"] != nil else { return }
        AppLinkOpener.open(UpdateModel.link, in: Bundle.main.bundleURL)
    }
}
