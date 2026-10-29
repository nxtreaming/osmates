import Foundation
import Observation
import Sparkle

// Only `make release` builds the app with the EdDSA key; without it Sparkle never starts (ADR-0083). Sparkle never
// asks whether to check: the welcome turns checks on next to the line that says so (ADR-0106).
@Observable
final class SoftwareUpdater {
    static let betaChannel = "beta"
    static let includesBetaVersionsKey = "includesBetaVersions"
    // Sparkle's own key, which its setting writes into the app's defaults.
    static let automaticChecksKey = "SUEnableAutomaticChecks"

    let isAvailable: Bool
    private(set) var canCheckForUpdates = false
    private(set) var allowsAutomaticUpdates = false
    private(set) var lastUpdateCheckDate: Date?
    private(set) var automaticallyChecksForUpdates = false
    private(set) var automaticallyDownloadsUpdates = false
    private(set) var includesBetaVersions: Bool

    private let controller: SPUStandardUpdaterController?
    private let delegate: UpdaterDelegate
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init() {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        isAvailable = !(key ?? "").isEmpty
        delegate = UpdaterDelegate(defaults: .standard)
        includesBetaVersions = UserDefaults.standard.bool(forKey: Self.includesBetaVersionsKey)
        controller =
            isAvailable
            ? SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: delegate, userDriverDelegate: nil)
            : nil
    }

    // Not in init: a `--register-daemon` run schedules no check.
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

    // The person or a profile set automatic checks: Sparkle writes the key once its setting changes.
    var hasChosenAutomaticChecks: Bool {
        UserDefaults.standard.object(forKey: Self.automaticChecksKey) != nil
    }

    func setAutomaticallyDownloadsUpdates(_ on: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = on
        refresh()
    }

    // Sparkle reads the channels at its next check, which the reset brings forward.
    func setIncludesBetaVersions(_ on: Bool) {
        delegate.defaults.set(on, forKey: Self.includesBetaVersionsKey)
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

    // Sparkle's delegate: the default channel is always allowed and Include beta versions adds the one `make release`
    // publishes betas to; Sparkle never asks whether to check (ADR-0106).
    private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
        let defaults: UserDefaults

        init(defaults: UserDefaults) {
            self.defaults = defaults
        }

        func allowedChannels(for updater: SPUUpdater) -> Set<String> {
            defaults.bool(forKey: SoftwareUpdater.includesBetaVersionsKey) ? [SoftwareUpdater.betaChannel] : []
        }

        func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
            false
        }
    }
}
