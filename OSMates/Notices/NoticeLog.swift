#if DEBUG
    import AppKit
    import Foundation
    import UserNotifications

    // A line for each post, skip and withdrawal, in the file the TestNoticeLog default names: NotificationsUITests
    // and IntegrationTests.Notices read what the app did without Notification Center's windows (ADR-0110 point 17).
    enum NoticeLog {
        static let key = "TestNoticeLog"

        struct Action: Encodable {
            var identifier: String
            var title: String
            var foreground: Bool
        }

        struct Line: Encodable {
            var event: String
            var id: String
            var category: String?
            var thread: String?
            var title: String?
            var body: String?
            var level: String?
            var sound: Bool?
            var actions: [Action]?
            var active: Bool
            var hidden: Bool
            var date: Date
        }

        // `content` and `actions` as the request posts them and its category registered them.
        @MainActor
        static func write(
            _ event: String, id: String, content: UNNotificationContent? = nil, actions: [UNNotificationAction] = []
        ) {
            guard let path = UserDefaults.standard.string(forKey: key) else { return }
            let line = Line(
                event: event, id: id, category: content?.categoryIdentifier, thread: content?.threadIdentifier,
                title: content?.title, body: content?.body, level: content.map { level($0.interruptionLevel) },
                sound: content.map { $0.sound != nil },
                actions: content.map { _ in
                    actions.map {
                        Action(
                            identifier: $0.identifier, title: $0.title, foreground: $0.options.contains(.foreground))
                    }
                },
                active: NSApp.isActive, hidden: NSApp.isHidden, date: .now)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard var data = try? encoder.encode(line) else { return }
            data.append(UInt8(ascii: "\n"))
            let url = URL(filePath: path)
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }

        private static func level(_ level: UNNotificationInterruptionLevel) -> String {
            switch level {
            case .passive: "passive"
            case .active: "active"
            case .timeSensitive: "timeSensitive"
            case .critical: "critical"
            @unknown default: "unknown"
            }
        }
    }
#endif
