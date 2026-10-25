import OSMatesApplication
import Synchronization

public final class FakeApprovalPresenter: ApprovalPresenter {
    private let opened = Mutex(0)

    public init() {}

    public var openings: Int {
        opened.withLock { $0 }
    }

    public func openApp() async {
        opened.withLock { $0 += 1 }
    }
}
