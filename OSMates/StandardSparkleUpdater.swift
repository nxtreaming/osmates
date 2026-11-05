import Foundation
import OSMatesApplication
import OSMatesPresentation
import Sparkle

extension SoftwareUpdater {
    // Only `make release` builds the app with the EdDSA key and a feed (ADR-0083).
    static func sparkle(bundle: Bundle = .main) -> SoftwareUpdater {
        let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? ""
        let channel = bundle.object(forInfoDictionaryKey: "OSMatesReleaseChannel") as? String
        guard !key.isEmpty, !feed.isEmpty else { return SoftwareUpdater(sparkle: nil, channel: channel) }
        let delegate = UpdaterDelegate()
        let updater = SoftwareUpdater(
            sparkle: StandardSparkleUpdater(bundle: bundle, delegate: delegate), channel: channel)
        delegate.updater = updater
        return updater
    }
}

// SPUUpdater with Sparkle's standard window, as SPUStandardUpdaterController makes them; each member is SPUUpdater's.
private final class StandardSparkleUpdater: SparkleUpdater {
    private let updater: SPUUpdater
    // SPUUpdater holds its delegate weakly.
    private let delegate: UpdaterDelegate

    init(bundle: Bundle, delegate: UpdaterDelegate) {
        self.delegate = delegate
        updater = SPUUpdater(
            hostBundle: bundle, applicationBundle: bundle,
            userDriver: SPUStandardUserDriver(hostBundle: bundle, delegate: nil), delegate: delegate)
    }

    var httpHeaders: [String: String]? {
        get { updater.httpHeaders }
        set { updater.httpHeaders = newValue }
    }

    var canCheckForUpdates: Bool { updater.canCheckForUpdates }
    var allowsAutomaticUpdates: Bool { updater.allowsAutomaticUpdates }
    var lastUpdateCheckDate: Date? { updater.lastUpdateCheckDate }

    var automaticallyChecksForUpdates: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }

    func start() throws {
        try updater.start()
    }

    func checkForUpdates() {
        updater.checkForUpdates()
    }

    func resetUpdateCycleAfterShortDelay() {
        updater.resetUpdateCycleAfterShortDelay()
    }

    // The properties Sparkle documents as KVO compliant; a check that ends changes canCheckForUpdates.
    func observeSettings(_ changed: @escaping @MainActor () -> Void) -> [NSKeyValueObservation] {
        [
            updater.observe(\.canCheckForUpdates) { _, _ in Task { @MainActor in changed() } },
            updater.observe(\.automaticallyChecksForUpdates) { _, _ in Task { @MainActor in changed() } },
            updater.observe(\.automaticallyDownloadsUpdates) { _, _ in Task { @MainActor in changed() } },
            updater.observe(\.allowsAutomaticUpdates) { _, _ in Task { @MainActor in changed() } },
        ]
    }
}

// Sparkle's delegate: the channels SoftwareUpdater allows, and no question whether to check (ADR-0106).
private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    weak var updater: SoftwareUpdater?

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        self.updater?.allowedChannels ?? []
    }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }
}
