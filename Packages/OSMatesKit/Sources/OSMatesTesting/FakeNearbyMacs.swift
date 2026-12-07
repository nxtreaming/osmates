import OSMatesApplication
import Synchronization

// Lists what a test announces; `browsing` says whether a consumer still follows it.
public final class FakeNearbyMacs: NearbyMacs, Sendable {
    private let state = Mutex<(continuation: AsyncStream<NearbyMacsUpdate>.Continuation?, browsing: Bool)>(
        (nil, false))

    public init() {}

    public func browse() -> AsyncStream<NearbyMacsUpdate> {
        AsyncStream { continuation in
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { $0 = (nil, false) }
            }
            state.withLock { $0 = (continuation, true) }
        }
    }

    public var browsing: Bool { state.withLock { $0.browsing } }

    public func announce(_ names: [String]) {
        send(.found(names))
    }

    // As a browse waits once the person turned OSMates off in Privacy & Security > Local Network.
    public func denyLocalNetwork() {
        send(.localNetworkDenied)
    }

    private func send(_ update: NearbyMacsUpdate) {
        _ = state.withLock { $0.continuation }?.yield(update)
    }
}
