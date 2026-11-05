import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Sparkle never asks whether to check: the welcome turns checks on next to the line that says so (ADR-0106).
@MainActor
@Observable
public final class SoftwareUpdater {
    public static let includesBetaVersionsKey = "includesBetaVersions"
    // Sparkle's own key, which its setting writes into the app's defaults.
    public static let automaticChecksKey = "SUEnableAutomaticChecks"

    public let isAvailable: Bool
    // `make release CHANNEL=beta` built it: it takes betas without Include beta versions.
    public let isBeta: Bool
    // Sparkle's reason, in a release built wrong.
    public private(set) var startFailure: String?
    public private(set) var canCheckForUpdates = false
    public private(set) var allowsAutomaticUpdates = false
    public private(set) var lastUpdateCheckDate: Date?
    public private(set) var automaticallyChecksForUpdates = false
    public private(set) var automaticallyDownloadsUpdates = false
    public private(set) var includesBetaVersions: Bool

    @ObservationIgnored private let sparkle: (any SparkleUpdater)?
    @ObservationIgnored private let channel: String?
    // nil is the app's own defaults, as `UserDefaults.standard`.
    @ObservationIgnored private let suite: String?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    // `channel` is the build's OSMatesReleaseChannel.
    public init(sparkle: (any SparkleUpdater)?, channel: String?, suite: String? = nil) {
        self.sparkle = sparkle
        self.channel = channel
        self.suite = suite
        isAvailable = sparkle != nil
        isBeta = channel == UpdateChannels.beta
        includesBetaVersions = UserDefaults(suiteName: suite)?.bool(forKey: Self.includesBetaVersionsKey) ?? false
    }

    // Not in init: a `--register-daemon` run schedules no check. The header goes on first, so the first check has it.
    public func start(betaToken: String?) {
        guard let sparkle, !isStarted else { return }
        sparkle.httpHeaders = Self.headers(betaToken)
        do {
            try sparkle.start()
        } catch {
            startFailure = error.localizedDescription
            return
        }
        isStarted = true
        observations = sparkle.observeSettings { [weak self] in self?.refresh() }
        refresh()
    }

    // Also covers a launch that couldn't read the keychain and started without the header (ADR-0154).
    public func carry(betaToken: String?) {
        let headers = Self.headers(betaToken)
        guard let sparkle, sparkle.httpHeaders != headers else { return }
        sparkle.httpHeaders = headers
        resetUpdateCycle()
    }

    // Sparkle's delegate asks before each check.
    public var allowedChannels: Set<String> {
        UpdateChannels.allowed(
            includesBetaVersions: UserDefaults(suiteName: suite)?.bool(forKey: Self.includesBetaVersionsKey) ?? false,
            runningChannel: channel)
    }

    public func checkForUpdates() {
        sparkle?.checkForUpdates()
    }

    public func setAutomaticallyChecksForUpdates(_ on: Bool) {
        sparkle?.automaticallyChecksForUpdates = on
        refresh()
    }

    // The person or a profile set automatic checks: Sparkle writes the key once its setting changes.
    public var hasChosenAutomaticChecks: Bool {
        UserDefaults(suiteName: suite)?.object(forKey: Self.automaticChecksKey) != nil
    }

    public func setAutomaticallyDownloadsUpdates(_ on: Bool) {
        sparkle?.automaticallyDownloadsUpdates = on
        refresh()
    }

    // Sparkle reads the channels at its next check, which the reset brings forward.
    public func setIncludesBetaVersions(_ on: Bool) {
        UserDefaults(suiteName: suite)?.set(on, forKey: Self.includesBetaVersionsKey)
        includesBetaVersions = on
        resetUpdateCycle()
    }

    public func refresh() {
        guard let sparkle else { return }
        canCheckForUpdates = sparkle.canCheckForUpdates
        allowsAutomaticUpdates = sparkle.allowsAutomaticUpdates
        lastUpdateCheckDate = sparkle.lastUpdateCheckDate
        automaticallyChecksForUpdates = sparkle.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = sparkle.automaticallyDownloadsUpdates
    }

    // Sparkle refuses a reset before its start, which reads the header and the channels anyway.
    private func resetUpdateCycle() {
        guard isStarted else { return }
        sparkle?.resetUpdateCycleAfterShortDelay()
    }

    private static func headers(_ betaToken: String?) -> [String: String]? {
        betaToken.map { [BetaToken.header: $0] }
    }
}

// A beta build takes betas without Include beta versions (ADR-0083 point 5, ADR-0154).
public enum UpdateChannels {
    public static let beta = "beta"

    public static func allowed(includesBetaVersions: Bool, runningChannel: String?) -> Set<String> {
        includesBetaVersions || runningChannel == beta ? [beta] : []
    }
}
