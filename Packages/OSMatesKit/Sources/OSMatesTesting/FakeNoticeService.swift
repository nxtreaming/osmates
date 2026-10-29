import Foundation
import OSMatesApplication
import OSMatesDomain

// Pages a test hands out one poll at a time; a poll with none waits until the next or the poll's end.
public actor FakeNoticeService: NoticeService {
    public struct Poll: Hashable, Sendable {
        public var after: UInt64?
        public var delivering: Bool
    }

    private var pages: [NoticePage] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    public private(set) var polls: [Poll] = []
    public private(set) var handled: [NoticeID] = []
    public var startedAt = Date(timeIntervalSince1970: 1000)

    public init() {}

    public func add(_ notices: [Notice]) {
        add([NoticePage(startedAt: startedAt, notices: notices)])
    }

    // Pages handed out in turn; the last one's start is the service's from then on.
    public func add(_ pages: [NoticePage]) {
        self.pages += pages
        if let last = pages.last {
            startedAt = last.startedAt
        }
        wakeAll()
    }

    public func notices(after sequence: UInt64?, waiting wait: Duration, delivering: Bool) async throws -> NoticePage {
        polls.append(Poll(after: sequence, delivering: delivering))
        if pages.isEmpty {
            let wake = Task {
                try? await Task.sleep(for: wait)
                self.wakeAll()
            }
            await withCheckedContinuation { waiting.append($0) }
            wake.cancel()
        }
        try Task.checkCancellation()
        guard !pages.isEmpty else { return NoticePage(startedAt: startedAt, notices: []) }
        return pages.removeFirst()
    }

    public func handleNotice(_ id: NoticeID, sequence: UInt64) async throws {
        handled.append(id)
    }

    private func wakeAll() {
        let waiters = waiting
        waiting = []
        for waiter in waiters {
            waiter.resume()
        }
    }
}
