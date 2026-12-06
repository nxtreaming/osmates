import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Sparkle

extension SoftwareUpdater {
    // Every build has the feed, and only `make release` builds the app with the EdDSA key (ADR-0083, ADR-0216).
    static func sparkle(bundle: Bundle = .main) -> SoftwareUpdater {
        let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        let channel = bundle.object(forInfoDictionaryKey: "OSMatesReleaseChannel") as? String
        let running = bundle.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String ?? ""
        guard !key.isEmpty else {
            return SoftwareUpdater(sparkle: nil, channel: channel, running: running)
        }
        let delegate = UpdaterDelegate(running: running)
        let updater = SoftwareUpdater(
            sparkle: StandardSparkleUpdater(bundle: bundle, delegate: delegate), channel: channel, running: running)
        delegate.updater = updater
        return updater
    }
}

// SPUUpdater with Sparkle's standard window, as SPUStandardUpdaterController makes them; each member is SPUUpdater's.
private final class StandardSparkleUpdater: SparkleUpdater {
    private let updater: SPUUpdater
    // SPUUpdater and its user driver hold their delegate weakly.
    private let delegate: UpdaterDelegate

    init(bundle: Bundle, delegate: UpdaterDelegate) {
        self.delegate = delegate
        updater = SPUUpdater(
            hostBundle: bundle, applicationBundle: bundle,
            userDriver: SPUStandardUserDriver(hostBundle: bundle, delegate: delegate), delegate: delegate)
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

    func checkForUpdatesInBackground() {
        updater.checkForUpdatesInBackground()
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

// Sparkle's delegate: the channels SoftwareUpdater allows, and only the releases Pro's year of updates covers (ADR-0164
// point 19).
private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    weak var updater: SoftwareUpdater?
    // The running build's CFBundleVersion, which Sparkle compares the items' versions with.
    private let running: String

    init(running: String) {
        self.running = running
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        self.updater?.allowedChannels ?? []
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

    // Sparkle has filtered the items by channel, system and skipped version; the rule osmatesd's check takes too picks
    // among them (ADR-0240).
    func bestValidUpdate(in appcast: SUAppcast, for updater: SPUUpdater) -> SUAppcastItem? {
        guard let model = self.updater else { return nil }
        let offer = model.offer(
            appcast.items, running: running, build: \.versionString, released: \.date,
            version: \.displayVersionString)
        return switch offer {
        case .sparklesPick: nil
        case .item(let item): item
        case .nothing: SUAppcastItem.empty()
        }
    }

    func updater(
        _ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        self.updater?.answered(skipping: choice == .skip ? updateItem.versionString : nil)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        self.updater?.checkEnded()
    }
}

// Gentle reminders: a scheduled check's alert waits for the Update item unless the release is critical (ADR-0240).
extension UpdaterDelegate: SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        update.isCriticalUpdate
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate else { return }
        self.updater?.hold(
            ReleaseOffer(
                version: update.displayVersionString, build: update.versionString, channel: update.channel,
                released: update.date))
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        self.updater?.hold(nil)
    }

    func standardUserDriverWillFinishUpdateSession() {
        self.updater?.hold(nil)
    }
}
