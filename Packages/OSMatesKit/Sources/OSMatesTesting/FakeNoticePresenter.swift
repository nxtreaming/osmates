import Foundation
import OSMatesApplication
import Synchronization

// Records each hidden open of the app with its time.
public final class FakeNoticePresenter: NoticePresenter {
    private let opened = Mutex<[ContinuousClock.Instant]>([])

    public init() {}

    public var openings: [ContinuousClock.Instant] {
        opened.withLock { $0 }
    }

    public func openAppHidden() async {
        opened.withLock { $0.append(.now) }
    }
}
