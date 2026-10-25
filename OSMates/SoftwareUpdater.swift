import Foundation
import Observation
import Sparkle

// Only `make release` builds the app with the EdDSA key; without it Sparkle never starts (ADR-0083).
@Observable
final class SoftwareUpdater {
    static let betaChannel = "beta"
    static let includesBetaVersionsKey = "includesBetaVersions"

    let isAvailable: Bool
    private(set) var canCheckForUpdates = false
    private(set) var allowsAutomaticUpdates = false
    private(set) var lastUpdateCheckDate: Date?
    private(set) var automaticallyChecksForUpdates = false
    private(set) var automaticallyDownloadsUpdates = false
    private(set) var includesBetaVersions: Bool

    private let controller: SPUStandardUpdaterController?
    private let channels: Channels
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init() {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        isAvailable = !(key ?? "").isEmpty
        channels = Channels(defaults: .standard)
        includesBetaVersions = UserDefaults.standard.bool(forKey: Self.includesBetaVersionsKey)
        controller =
            isAvailable
            ? SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: channels, userDriverDelegate: nil)
            : nil
    }

    // Not in init: a `--register-daemon` run must not count as a launch for Sparkle's second-launch question.
    func start() {
        guard let controller else { return }
        controller.startUpdater()
        let updater = controller.updater
        // The properties Sparkle documents as KVO compliant; a check that ends changes canCheckForUpdates.
        observations = [
            updater.observe(\.canCheckForUpdates) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
            updater.observe(\.automaticallyChecksForUpdates) { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            },
            updater.observe(\.automaticallyDownloadsUpdates) { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            },
            updater.observe(\.allowsAutomaticUpdates) { [weak self] _, _ in Task { @MainActor in self?.refresh() } },
        ]
        refresh()
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ on: Bool) {
        controller?.updater.automaticallyChecksForUpdates = on
        refresh()
    }

    func setAutomaticallyDownloadsUpdates(_ on: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = on
        refresh()
    }

    // Sparkle reads the channels at its next check, which the reset brings forward.
    func setIncludesBetaVersions(_ on: Bool) {
        channels.defaults.set(on, forKey: Self.includesBetaVersionsKey)
        includesBetaVersions = on
        controller?.updater.resetUpdateCycleAfterShortDelay()
    }

    func refresh() {
        guard let updater = controller?.updater else { return }
        canCheckForUpdates = updater.canCheckForUpdates
        allowsAutomaticUpdates = updater.allowsAutomaticUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
    }

    // The default channel is always allowed; Include beta versions adds the one `make release` publishes betas to.
    private final class Channels: NSObject, SPUUpdaterDelegate {
        let defaults: UserDefaults

        init(defaults: UserDefaults) {
            self.defaults = defaults
        }

        func allowedChannels(for updater: SPUUpdater) -> Set<String> {
            defaults.bool(forKey: SoftwareUpdater.includesBetaVersionsKey) ? [SoftwareUpdater.betaChannel] : []
        }
    }
}
