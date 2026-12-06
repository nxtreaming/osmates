import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import UserNotifications
import os

// osmatesd's notices in the notification center: their content, their fixed categories and what a response does, on
// the machine the notice is about whatever its name is now (ADR-0110 points 10 and 11).
@MainActor
final class NoticeNotifications {
    // A fixed set, registered at the app's start with the others: the center replaces its categories whole. A share's
    // changed files have Show in Finder, as a diff has (ADR-0168).
    static let categories = Set(
        Notice.actionSets.map { actions in
            UNNotificationCategory(
                identifier: Notice.category(of: actions), actions: actions.map { action($0) }, intentIdentifiers: [],
                options: [.hiddenPreviewsShowTitle])
        }
    ).union([
        UNNotificationCategory(
            identifier: Notice.returnPathsCategory,
            actions: [UNNotificationAction(identifier: "show-in-finder", title: String(localized: "Show in Finder"))],
            intentIdentifiers: [], options: [.hiddenPreviewsShowTitle])
    ])

    private static func action(_ action: NoticeAction) -> UNNotificationAction {
        let (title, symbol) =
            switch action {
            case .start: (RecoveryAction.start(machine: "", withoutNetwork: false, queue: false).title(), "play.fill")
            case .resume: (RecoveryAction.resumeCreation(name: "", file: nil).title(), "arrow.clockwise")
            case .resumeFile:
                (RecoveryAction.resumeCreation(name: "", file: .iso).title(needsFile: true), "arrow.clockwise")
            case .page: (RecoveryAction.openPage(.windowsArm64Download).title(), "safari")
            case .snapshots: (MachineAction.showSnapshots.title, "clock.arrow.circlepath")
            }
        return UNNotificationAction(
            identifier: action.rawValue, title: title, options: bringsForward(action) ? [.foreground] : [],
            icon: UNNotificationActionIcon(systemImageName: symbol))
    }

    // Start shows the machine's window, a resume that takes a file shows the open panel and Show Snapshots the
    // library; the others need no window.
    private static func bringsForward(_ action: NoticeAction) -> Bool {
        action == .start || action == .resumeFile || action == .snapshots
    }

    static func content(of notice: Notice) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.threadIdentifier = notice.thread
        content.interruptionLevel = .active
        content.categoryIdentifier = notice.category
        if notice.makesSound {
            content.sound = .default
        }
        // Until OSMates is active again or osmatesd withdraws it (ADR-0240).
        if case .updateAvailable = notice.subject {
            content.badge = 1
        }
        var info = ["notice": encoded(notice)]
        if case .diffTaken(_, _, let path, _, _) = notice.subject {
            info["path"] = path
        }
        content.userInfo = info
        return content
    }

    weak var library: LibraryModel?
    weak var navigation: LibraryNavigation?
    private let authorization: NotificationAuthorization
    private let diffs: WorkspaceNotifications
    private let logger = Logger(subsystem: "com.osmates.OSMates", category: "notifications")
    private var activations: (any NSObjectProtocol)?

    init(authorization: NotificationAuthorization, diffs: WorkspaceNotifications) {
        self.authorization = authorization
        self.diffs = diffs
        activations = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Self.clearBadge()
        }
    }

    private nonisolated static func clearBadge() {
        Task { try? await UNUserNotificationCenter.current().setBadgeCount(0) }
    }

    func post(_ notice: Notice) async {
        let content = Self.content(of: notice)
        // The person may allow notifications later, in System Settings: the center refuses the request until then.
        await authorization.ask()
        guard !Task.isCancelled else { return }
        #if DEBUG
            NoticeLog.write(
                "post", id: notice.id.rawValue, content: content,
                actions: Self.categories.union([WorkspaceNotifications.category])
                    .first { $0.identifier == content.categoryIdentifier }?.actions ?? [])
        #endif
        await NotificationRequests.add(
            UNNotificationRequest(identifier: notice.id.rawValue, content: content, trigger: nil), logger: logger)
    }

    func skipped(_ notice: Notice) {
        #if DEBUG
            NoticeLog.write("skip", id: notice.id.rawValue)
        #endif
    }

    func withdraw(_ id: NoticeID) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [id.rawValue])
        center.removePendingNotificationRequests(withIdentifiers: [id.rawValue])
        if id == .update {
            Self.clearBadge()
        }
        #if DEBUG
            NoticeLog.write("withdraw", id: id.rawValue)
        #endif
    }

    // Only notices': questions and updates have identifiers of their own.
    func delivered() async -> Set<NoticeID> {
        Set(await Self.deliveredIdentifiers().map(NoticeID.init(rawValue:)).filter(\.isWithdrawable))
    }

    private nonisolated static func deliveredIdentifiers() async -> [String] {
        await UNUserNotificationCenter.current().deliveredNotifications().map(\.request.identifier)
    }

    // The delegate's path, which a Debug fixture's responses take too.
    func respond(action: String, info: [String: String]) async {
        guard let text = info["notice"], let notice = try? JSONDecoder().decode(Notice.self, from: Data(text.utf8))
        else { return }
        await respond(to: notice, action: action)
    }

    // A click shows the subject; an action does what the library does for it.
    func respond(to notice: Notice, action: String) async {
        if case .diffTaken(_, _, let path, _, _) = notice.subject {
            diffs.respond(info: ["path": path])
            return
        }
        // The action and a click both select the files, a removed one's folder.
        if case .returnPathsChanged(_, _, let changes, _) = notice.subject {
            NSWorkspace.shared.activateFileViewerSelecting(changes.map { URL(filePath: $0.shownInFinder) })
            return
        }
        if case .updateAvailable = notice.subject {
            await bringForward()
            OSMatesApp.updater.checkForUpdates()
            return
        }
        guard action != UNNotificationDefaultActionIdentifier else {
            await bringForward()
            guard let library, await library.waitUntilLoaded(within: .seconds(30)) else { return }
            if let machine = notice.machine {
                await library.reveal(machine)
            }
            return
        }
        if NoticeAction(rawValue: action) == .snapshots, let machine = notice.machine {
            await bringForward()
            guard let library, await library.waitUntilLoaded(within: .seconds(30)) else { return }
            navigation?.show(machine: machine, in: .snapshots)
            return
        }
        guard let offered = NoticeAction(rawValue: action),
            let recovery = notice.actions.first(where: { NoticeAction($0) == offered })
        else { return }
        if case .openPage(let link) = recovery {
            NSWorkspace.shared.open(link.url)
            return
        }
        guard let machine = notice.machine else { return }
        if Self.bringsForward(offered) {
            await bringForward()
        }
        guard let library, await library.waitUntilLoaded(within: .seconds(30)) else { return }
        await library.perform(recovery, onMachine: machine)
    }

    // The person asked for it: a hidden launch's windows show, and a machine's window may come forward (ADR-0074).
    // activate() only asks; the system makes OSMates active a moment after the person's click.
    private func bringForward() async {
        NSApp.unhide(nil)
        NSApp.activate()
        let deadline = ContinuousClock.now + .seconds(5)
        while !NSApp.isActive, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func encoded(_ notice: Notice) -> String {
        (try? JSONEncoder().encode(notice)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
