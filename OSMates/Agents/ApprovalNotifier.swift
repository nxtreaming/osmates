import AppKit
import OSMatesDomain
import OSMatesPresentation
import UserNotifications

// While OSMates is not in front, a question bounces its Dock icon once and posts a notification whose only action is
// Don't Allow; a click on it brings the question's sheet forward. Only the sheet allows (ADR-0077 point 7). It goes
// to its machine's thread, or the agents' (ADR-0110 point 10).
@MainActor
final class ApprovalNotifier {
    nonisolated static let identifier = "approval"
    static let category = UNNotificationCategory(
        identifier: identifier,
        actions: [UNNotificationAction(identifier: deny, title: String(localized: "Don’t Allow"), options: [])],
        intentIdentifiers: [], options: [.hiddenPreviewsShowTitle])
    static let deny = "deny"

    weak var approvals: ApprovalModel?
    private let authorization: NotificationAuthorization

    init(authorization: NotificationAuthorization) {
        self.authorization = authorization
    }

    static func thread(of question: ApprovalRequest) -> String {
        if case .machine(let machine) = question.subject.target { "machine-\(machine)" } else { "agents" }
    }

    func announce(_ question: ApprovalRequest) {
        guard !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(AgentText.name(question.client)) asks for permission")
        content.body = AgentText.summary(question.subject)
        content.threadIdentifier = Self.thread(of: question)
        content.interruptionLevel = .active
        content.categoryIdentifier = Self.identifier
        content.userInfo = ["approval": question.id.description]
        let request = UNNotificationRequest(identifier: question.id.description, content: content, trigger: nil)
        #if DEBUG
            NoticeLog.write("post", id: question.id.description, content: content, actions: Self.category.actions)
        #endif
        Task {
            await authorization.ask()
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    func withdraw(_ id: ApprovalID) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [id.description])
        center.removePendingNotificationRequests(withIdentifiers: [id.description])
    }

    func respond(to action: String, info: [String: String]) {
        guard let text = info["approval"], let id = ApprovalID(text), let approvals else { return }
        if action == Self.deny {
            Task { try? await approvals.answer(id, with: .deny) }
        } else {
            approvals.show(id)
            NSApp.unhide(nil)
            NSApp.activate()
        }
    }
}
