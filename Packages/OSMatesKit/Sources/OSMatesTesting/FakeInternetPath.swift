import OSMatesApplication
import Synchronization

// The Mac's own path, as steady as a test says (ADR-0109).
public final class FakeInternetPath: HostInternetPath {
    private let current: Mutex<Duration?>

    public init(steadiness: Duration? = .seconds(60)) {
        current = Mutex(steadiness)
    }

    public var steady: Duration? {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }

    public func steadiness() -> Duration? {
        steady
    }
}
