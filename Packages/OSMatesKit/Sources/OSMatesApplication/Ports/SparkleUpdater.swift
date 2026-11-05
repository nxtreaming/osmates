import Foundation

// SPUUpdater's members in Sparkle's own names; the app's StandardSparkleUpdater forwards each one (ADR-0083).
@MainActor
public protocol SparkleUpdater: AnyObject {
    // On the feed's, the notes' and the updates' requests.
    var httpHeaders: [String: String]? { get set }
    var canCheckForUpdates: Bool { get }
    var allowsAutomaticUpdates: Bool { get }
    var lastUpdateCheckDate: Date? { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    func start() throws
    func checkForUpdates()
    func resetUpdateCycleAfterShortDelay()
    // `changed` runs after a property above changes, while the observations are kept.
    func observeSettings(_ changed: @escaping @MainActor () -> Void) -> [NSKeyValueObservation]
}
