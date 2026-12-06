import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// osmatesd's notices, which the app posts or skips when the person already looks at what they say (ADR-0110). Runs
// from the app's start, also when osmatesd opened it hidden.
@MainActor
@Observable
public final class NoticeModel {
    public struct Timing: Sendable {
        public var poll: Duration
        public var retry: Duration

        public init(poll: Duration = .seconds(25), retry: Duration = .seconds(2)) {
            self.poll = poll
            self.retry = retry
        }
    }

    public struct Alerts {
        // Adds nothing once its task is cancelled: osmatesd withdrew the notice or published it again meanwhile.
        public var post: @MainActor (Notice) async -> Void
        public var skip: @MainActor (Notice) -> Void
        public var withdraw: @MainActor (NoticeID) -> Void
        public var delivered: @MainActor () async -> Set<NoticeID>
        // Whether macOS lets the app notify: allowed, provisional, or not asked yet.
        public var delivering: @MainActor () async -> Bool
        // The release of the update notice while osmatesd holds it, posted or not (ADR-0240).
        public var release: @MainActor (ReleaseOffer?) -> Void

        public init(
            post: @escaping @MainActor (Notice) async -> Void = { _ in },
            skip: @escaping @MainActor (Notice) -> Void = { _ in },
            withdraw: @escaping @MainActor (NoticeID) -> Void = { _ in },
            delivered: @escaping @MainActor () async -> Set<NoticeID> = { [] },
            delivering: @escaping @MainActor () async -> Bool = { true },
            release: @escaping @MainActor (ReleaseOffer?) -> Void = { _ in }
        ) {
            self.post = post
            self.skip = skip
            self.withdraw = withdraw
            self.delivered = delivered
            self.delivering = delivering
            self.release = release
        }
    }

    // What the person looks at now.
    public struct Context {
        public var appIsActive: @MainActor () -> Bool
        public var frontmostProcess: @MainActor () -> Int32?

        public init(
            appIsActive: @escaping @MainActor () -> Bool = { false },
            frontmostProcess: @escaping @MainActor () -> Int32? = { nil }
        ) {
            self.appIsActive = appIsActive
            self.frontmostProcess = frontmostProcess
        }
    }

    @ObservationIgnored private var after: UInt64?
    @ObservationIgnored private var startedAt: Date?
    // The sequence of each notice this app posted or skipped, which a page may bring again before osmatesd marks it.
    @ObservationIgnored private var handled: [NoticeID: UInt64] = [:]
    @ObservationIgnored private var posting: [NoticeID: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private let service: any NoticeService
    @ObservationIgnored private let alerts: Alerts
    @ObservationIgnored private let context: Context
    @ObservationIgnored private let timing: Timing

    public init(service: any NoticeService, alerts: Alerts, context: Context, timing: Timing = Timing()) {
        self.service = service
        self.alerts = alerts
        self.context = context
        self.timing = timing
    }

    // For as long as the app runs; osmatesd opens the app hidden when nobody follows them.
    public func run() async {
        while !Task.isCancelled {
            do {
                let delivering = await alerts.delivering()
                var page = try await service.notices(after: after, waiting: timing.poll, delivering: delivering)
                if page.startedAt != startedAt {
                    // osmatesd restarted, and its notices began again from 1; or this app started, and what it
                    // delivered before may have ended while it was not running.
                    if startedAt != nil {
                        after = nil
                        handled = [:]
                        page = try await service.notices(after: nil, waiting: .zero, delivering: delivering)
                    }
                    startedAt = page.startedAt
                    await forgetDelivered(besides: page)
                }
                await take(page)
            } catch is CancellationError {
                return
            } catch {
                try? await Task.sleep(for: timing.retry)
            }
        }
    }

    // A ready, stopped, hang or room notification osmatesd no longer has goes; diffs stay.
    private func forgetDelivered(besides page: NoticePage) async {
        let kept = Set(page.notices.filter { !$0.isWithdrawn }.map(\.id))
        if !kept.contains(.update) {
            alerts.release(nil)
        }
        for id in Array(posting.keys) where !kept.contains(id) && id.isWithdrawable {
            posting.removeValue(forKey: id)?.task.cancel()
        }
        for id in await alerts.delivered() where !kept.contains(id) && id.isWithdrawable {
            alerts.withdraw(id)
        }
    }

    func take(_ page: NoticePage) async {
        for notice in page.notices.sorted(by: { $0.sequence < $1.sequence }) {
            after = max(after ?? 0, notice.sequence)
            if case .updateAvailable(let offer) = notice.subject {
                alerts.release(notice.isWithdrawn ? nil : offer)
            }
            if notice.isWithdrawn {
                handled[notice.id] = nil
                posting.removeValue(forKey: notice.id)?.task.cancel()
                alerts.withdraw(notice.id)
                continue
            }
            guard !notice.isHandled, handled[notice.id] != notice.sequence else { continue }
            handled[notice.id] = notice.sequence
            if isLookedAt(notice) {
                alerts.skip(notice)
            } else {
                post(notice)
            }
            try? await service.handleNotice(notice.id, sequence: notice.sequence)
        }
    }

    // Its own task: the first post waits for the person to answer macOS' prompt for permission, while polls and
    // withdrawals go on.
    private func post(_ notice: Notice) {
        posting[notice.id]?.task.cancel()
        let (alerts, token) = (alerts, UUID())
        posting[notice.id] = (
            token,
            Task {
                await alerts.post(notice)
                if posting[notice.id]?.token == token {
                    posting[notice.id] = nil
                }
            }
        )
    }

    // A creation or a newer release while OSMates is the active app, a hang while its window is in front. Room, the
    // Mac's memory, diffs, a share's changed return paths, a machine left out at login, not started once made or left
    // stopped by its watchdog, and a macOS update with no save always post. osmatesd tells no ready notice of a machine
    // it starts once made, whose window is the news (ADR-0233).
    private func isLookedAt(_ notice: Notice) -> Bool {
        switch notice.subject {
        case .ready, .creationStopped, .updateAvailable:
            context.appIsActive()
        case .notResponding(_, _, _, let worker):
            worker != nil && context.frontmostProcess() == worker
        case .roomRunningLow, .pausedForRoom, .diffTaken, .notStartedAtLogin, .notStartedWhenReady, .overMemoryBudget,
            .stoppedByWatchdog,
            .macOSUpdateNotSaved, .returnPathsChanged, .macLowOnMemory:
            false
        }
    }
}
