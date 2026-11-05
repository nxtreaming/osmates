import Foundation
import OSMatesApplication

// SPUUpdater without a feed or a request, keeping its calls in order.
@MainActor
public final class FakeSparkleUpdater: SparkleUpdater {
    public enum Event: Hashable, Sendable {
        case headers([String: String]?)
        case started
        case checked
        case reset
    }

    public struct StartFailure: Error, LocalizedError {
        public var errorDescription: String? { "the EdDSA key could not be decoded" }

        public init() {}
    }

    public private(set) var events: [Event] = []
    public var refusesToStart = false
    public private(set) var isObserved = false

    public var httpHeaders: [String: String]? {
        didSet { events.append(.headers(httpHeaders)) }
    }

    public var canCheckForUpdates = false
    public var allowsAutomaticUpdates = false
    public var lastUpdateCheckDate: Date?
    public var automaticallyChecksForUpdates = false
    public var automaticallyDownloadsUpdates = false
    private var changed: (@MainActor () -> Void)?

    public var resets: Int {
        events.count { $0 == .reset }
    }

    public init() {}

    public func start() throws {
        if refusesToStart {
            throw StartFailure()
        }
        events.append(.started)
        canCheckForUpdates = true
    }

    public func checkForUpdates() {
        events.append(.checked)
    }

    public func resetUpdateCycleAfterShortDelay() {
        events.append(.reset)
    }

    public func observeSettings(_ changed: @escaping @MainActor () -> Void) -> [NSKeyValueObservation] {
        self.changed = changed
        isObserved = true
        return []
    }

    // A change as Sparkle makes it, which its KVO then reports.
    public func change(_ edit: (FakeSparkleUpdater) -> Void) {
        edit(self)
        changed?()
    }
}
