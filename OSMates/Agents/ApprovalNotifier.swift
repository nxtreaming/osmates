import AppKit
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation
import UserNotifications

// In front means OSMates is active with the Agent Question window on screen. A question that comes while OSMates is
// active otherwise opens its link, which opens or restores the window; while OSMates is not active it bounces its Dock
// icon once and posts a notification whose only action is Don't Allow, and a click on it opens the question's link in
// this copy. Only the window allows (ADR-0077 point 7, ADR-0111, ADR-0155 point 11). It goes to its machine's thread,
// or the agents' (ADR-0110 point 10). A paired Mac's question does the same through that Mac's link (ADR-0151 point 7).
@MainActor
final class ApprovalNotifier {
    nonisolated static let identifier = "approval"
    static let category = UNNotificationCategory(
        identifier: identifier,
        actions: [UNNotificationAction(identifier: deny, title: String(localized: "Don’t Allow"), options: [])],
        intentIdentifiers: [], options: [.hiddenPreviewsShowTitle])
    static let deny = "deny"

    weak var approvals: ApprovalModel?
    weak var remoteMacs: RemoteMacsModel?
    var isInFront: @MainActor () -> Bool = { false }
    private let authorization: NotificationAuthorization

    init(authorization: NotificationAuthorization) {
        self.authorization = authorization
    }

    static func thread(of question: ApprovalRequest) -> String {
        if case .machine(let machine) = question.subject.target { "machine-\(machine)" } else { "agents" }
    }

    func announce(_ question: ApprovalRequest, on mac: RemoteDeviceID, named name: String) {
        if isInFront() {
            return
        }
        let link = RemoteApprovalLink(mac: mac, question: question.id)
        if NSApp.isActive {
            AppLinkOpener.open(link.url, in: Bundle.main.bundleURL)
            return
        }
        NSApp.requestUserAttention(.informationalRequest)
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(AgentText.name(question.client)) asks for permission on “\(name)”")
        content.body = AgentText.summary(question.subject)
        content.threadIdentifier = mac.description
        content.interruptionLevel = .active
        content.categoryIdentifier = Self.identifier
        content.userInfo = ["approval": question.id.description, "mac": mac.description]
        post(UNNotificationRequest(identifier: question.id.description, content: content, trigger: nil))
    }

    func announce(_ question: ApprovalRequest) {
        if isInFront() {
            return
        }
        if NSApp.isActive {
            AppLinkOpener.open(question.id.url, in: Bundle.main.bundleURL)
            return
        }
        NSApp.requestUserAttention(.informationalRequest)
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(AgentText.name(question.client)) asks for permission")
        content.body = AgentText.summary(question.subject)
        content.threadIdentifier = Self.thread(of: question)
        content.interruptionLevel = .active
        content.categoryIdentifier = Self.identifier
        content.userInfo = ["approval": question.id.description]
        post(UNNotificationRequest(identifier: question.id.description, content: content, trigger: nil))
    }

    private func post(_ request: UNNotificationRequest) {
        #if DEBUG
            NoticeLog.write("post", id: request.identifier, content: request.content, actions: Self.category.actions)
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
        guard let text = info["approval"], let id = ApprovalID(text) else { return }
        if let mac = info["mac"] {
            guard let mac = RemoteDeviceID(mac), let remoteMacs else { return }
            respond(to: action, link: RemoteApprovalLink(mac: mac, question: id), of: remoteMacs)
            return
        }
        guard let approvals else { return }
        if action == Self.deny {
            Task { try? await approvals.answer(id, with: .deny) }
        } else {
            NSApp.unhide(nil)
            AppLinkOpener.open(id.url, in: Bundle.main.bundleURL)
        }
    }

    private func respond(to action: String, link: RemoteApprovalLink, of remoteMacs: RemoteMacsModel) {
        if action == Self.deny {
            Task { try? await remoteMacs.deny(link) }
        } else {
            NSApp.unhide(nil)
            AppLinkOpener.open(link.url, in: Bundle.main.bundleURL)
        }
    }
}
