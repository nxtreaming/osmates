import AppKit
import OSMatesPlatform
import OSMatesPresentation
import UserNotifications
import os

// The update's notifications: a call to finish it unless the library is in front, whose action opens the library with
// the sheet, and a machine that came back from its disk or did not come back, in a category of its own without that
// action, whose click opens the library (ADR-0093 points 5 and 17, ADR-0111, B-D01).
@MainActor
final class UpdateNotifications {
    nonisolated static let identifier = "update"
    nonisolated static let problemIdentifier = "update-problem"
    nonisolated static let finishAction = "finish-update"
    static let category = UNNotificationCategory(
        identifier: identifier,
        actions: [UNNotificationAction(identifier: finishAction, title: String(localized: "Finish Update…"))],
        intentIdentifiers: [], options: [.hiddenPreviewsShowTitle])
    static let problemCategory = UNNotificationCategory(
        identifier: problemIdentifier, actions: [], intentIdentifiers: [], options: [.hiddenPreviewsShowTitle])
    private let authorization: NotificationAuthorization
    private let logger = Logger(subsystem: "com.osmates.OSMates", category: "notifications")

    init(authorization: NotificationAuthorization) {
        self.authorization = authorization
    }

    func askToFinish() {
        post(
            title: String(localized: "Finish updating OSMates"),
            body: String(localized: "Machines or jobs still run in the earlier OSMates. Choose what happens to them."),
            category: Self.identifier)
    }

    func announce(_ problem: UpdateModel.Problem) {
        post(title: problem.machine, body: problem.detail, category: Self.problemIdentifier)
    }

    private func post(title: String, body: String, category: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.interruptionLevel = .active
        content.categoryIdentifier = category
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        #if DEBUG
            NoticeLog.write(
                "post", id: request.identifier, content: content,
                actions: category == Self.identifier ? Self.category.actions : [])
        #endif
        Task {
            await authorization.ask()
            await NotificationRequests.add(request, logger: logger)
        }
    }

    // The call to finish's action and click open the library with the sheet, a problem's click the library, in this
    // copy (ADR-0111): the update's link opens the sheet only while there is something to finish.
    func respond() {
        NSApp.unhide(nil)
        AppLinkOpener.open(UpdateModel.link, in: Bundle.main.bundleURL)
    }
}
