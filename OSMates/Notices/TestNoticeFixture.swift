#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain
    import Synchronization
    import UserNotifications

    // NotificationsUITests' osmatesd: notices, withdrawals and responses replayed from the file the TestNoticeFixture
    // default names, each a number of seconds after the one before and, when it names a file, once the test made it; a
    // response takes the delegate's path (ADR-0110 point 17).
    final class TestNoticeFixture: NoticeService {
        static let key = "TestNoticeFixture"

        struct Step: Codable {
            var after: Double
            var waitsFor: String?
            var notice: Notice?
            var withdraw: NoticeID?
            var respond: Response?
        }

        // An action's identifier, or nil for a click.
        struct Response: Codable {
            var id: NoticeID
            var action: String?
        }

        private struct State {
            var sequence: UInt64 = 0
            var notices: [NoticeID: Notice] = [:]
            var started = false
        }

        private let steps: [Step]
        private let respond: @MainActor (Notice, String) async -> Void
        private let state = Mutex(State())
        private let startedAt = Date.now

        static func load(respond: @escaping @MainActor (Notice, String) async -> Void) -> TestNoticeFixture? {
            guard let path = UserDefaults.standard.string(forKey: key),
                let data = try? Data(contentsOf: URL(filePath: path)),
                let steps = try? JSONDecoder().decode([Step].self, from: data)
            else { return nil }
            return TestNoticeFixture(steps: steps, respond: respond)
        }

        private init(steps: [Step], respond: @escaping @MainActor (Notice, String) async -> Void) {
            self.steps = steps
            self.respond = respond
        }

        func notices(after sequence: UInt64?, waiting wait: Duration, delivering: Bool) async throws -> NoticePage {
            if state.withLock({ state in
                defer { state.started = true }
                return !state.started
            }) {
                Task { await replay() }
            }
            let deadline = ContinuousClock.now + wait
            while true {
                let found = state.withLock { state in
                    state.notices.values.filter { $0.sequence > (sequence ?? 0) }.sorted { $0.sequence < $1.sequence }
                }
                if !found.isEmpty || ContinuousClock.now >= deadline {
                    return NoticePage(startedAt: startedAt, notices: found)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        func handleNotice(_ id: NoticeID, sequence: UInt64) async throws {
            state.withLock { state in
                if state.notices[id]?.sequence == sequence {
                    state.notices[id]?.isHandled = true
                }
            }
        }

        private func replay() async {
            for step in steps {
                while let file = step.waitsFor, !FileManager.default.fileExists(atPath: file) {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                try? await Task.sleep(for: .milliseconds(Int(step.after * 1000)))
                if let notice = step.notice {
                    state.withLock { state in
                        state.sequence += 1
                        var notice = notice
                        notice.sequence = state.sequence
                        notice.isHandled = false
                        notice.isWithdrawn = false
                        state.notices[notice.id] = notice
                    }
                }
                if let id = step.withdraw {
                    state.withLock { state in
                        state.sequence += 1
                        state.notices[id]?.sequence = state.sequence
                        state.notices[id]?.isWithdrawn = true
                    }
                }
                if let response = step.respond, let notice = state.withLock({ $0.notices[response.id] }) {
                    await respond(notice, response.action ?? UNNotificationDefaultActionIdentifier)
                }
            }
        }
    }
#endif
