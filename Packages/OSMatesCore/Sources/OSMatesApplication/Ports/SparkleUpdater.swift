import Foundation

// SPUUpdater's members in Sparkle's own names; the app's StandardSparkleUpdater forwards each one (ADR-0083).
@MainActor
public protocol SparkleUpdater: AnyObject {
    var canCheckForUpdates: Bool { get }
    var allowsAutomaticUpdates: Bool { get }
    var lastUpdateCheckDate: Date? { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    func start() throws
    func checkForUpdates()
    func checkForUpdatesInBackground()
    func resetUpdateCycleAfterShortDelay()
    // `changed` runs after a property above changes, while the observations are kept.
    func observeSettings(_ changed: @escaping @MainActor () -> Void) -> [NSKeyValueObservation]
}
