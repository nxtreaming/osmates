import OSMatesApplication
import Synchronization

// Lists what a test announces; `browsing` says whether a consumer still follows it.
public final class FakeNearbyMacs: NearbyMacs, Sendable {
    private let state = Mutex<(continuation: AsyncStream<[String]>.Continuation?, browsing: Bool)>((nil, false))

    public init() {}

    public func names() -> AsyncStream<[String]> {
        AsyncStream { continuation in
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { $0 = (nil, false) }
            }
            state.withLock { $0 = (continuation, true) }
        }
    }

    public var browsing: Bool { state.withLock { $0.browsing } }

    public func announce(_ names: [String]) {
        _ = state.withLock { $0.continuation }?.yield(names)
    }
}
