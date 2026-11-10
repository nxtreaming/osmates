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
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard !key.isEmpty, !feed.isEmpty else {
            return SoftwareUpdater(sparkle: nil, channel: channel, version: version)
        }
        let delegate = UpdaterDelegate(
            running: bundle.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String ?? "")
        let updater = SoftwareUpdater(
            sparkle: StandardSparkleUpdater(bundle: bundle, delegate: delegate), channel: channel, version: version)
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

// Sparkle's delegate: the channels SoftwareUpdater allows, no question whether to check (ADR-0106), and only the
// releases Pro's year of updates covers (ADR-0164 point 19).
private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    weak var updater: SoftwareUpdater?
    // The running build's CFBundleVersion, which Sparkle compares the items' versions with.
    private let running: String
    private let versions = SUStandardVersionComparator()

    init(running: String) {
        self.running = running
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        self.updater?.allowedChannels ?? []
    }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard self.updater?.mayCheck(inBackground: updateCheck == .updatesInBackground) ?? true else {
            // Sparkle logs this for a background check, which runs once the edition is read, and shows it for one the
            // person asked for.
            throw NSError(
                domain: "com.osmates.OSMates.updates", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: String(
                        localized:
                            "OSMates couldn’t read this Mac’s edition, which decides the updates it gets. Settings > Account says why."
                    )
                ])
        }
    }

    // Sparkle has filtered the items by channel, system and skipped version; an item no newer than the running build
    // is never picked.
    func bestValidUpdate(in appcast: SUAppcast, for updater: SPUUpdater) -> SUAppcastItem? {
        guard let model = self.updater else { return nil }
        let newer = appcast.items.filter {
            versions.compareVersion(running, toVersion: $0.versionString) == .orderedAscending
        }
        let offer = model.offer(
            newer, released: \.date, version: \.displayVersionString,
            isNewer: { versions.compareVersion($1.versionString, toVersion: $0.versionString) == .orderedAscending })
        return switch offer {
        case .sparklesPick: nil
        case .item(let item): item
        case .nothing: SUAppcastItem.empty()
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        self.updater?.checkEnded()
    }
}
