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
    // What osmatesd last said of this Mac's year of updates (ADR-0164 point 10).
    public private(set) var coverage: UpdateCoverage
    // The newest release the last check left out for the year.
    public private(set) var uncovered: UncoveredRelease?
    // Reads the edition again, which comes back through `cover(_:)`; the account model sets it.
    @ObservationIgnored public var readsEdition: (@MainActor () async -> Void)?

    @ObservationIgnored private let sparkle: (any SparkleUpdater)?
    @ObservationIgnored private let channel: String?
    // nil is the app's own defaults, as `UserDefaults.standard`.
    @ObservationIgnored private let suite: String?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var deferredCheck = false
    @ObservationIgnored private var anyway = false
    @ObservationIgnored private var leftOut: UncoveredRelease?
    @ObservationIgnored private var reading: Task<Void, Never>?

    // `channel` is the build's OSMatesReleaseChannel, `version` its CFBundleShortVersionString: a build before 1.0.0
    // has no year of updates, as osmatesd decides, whatever its channel (ADR-0164 point 5).
    public init(sparkle: (any SparkleUpdater)?, channel: String?, version: String? = nil, suite: String? = nil) {
        self.sparkle = sparkle
        self.channel = channel
        self.suite = suite
        isAvailable = sparkle != nil
        isBeta = channel == UpdateChannels.beta
        includesBetaVersions = UserDefaults(suiteName: suite)?.bool(forKey: Self.includesBetaVersionsKey) ?? false
        let beforeOnePointZero = version.map(ReleaseStage.isBeforeOnePointZero) ?? false
        coverage = beforeOnePointZero ? .every : .unread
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

    // A check the person asks for before osmatesd told the edition reads it first, so Sparkle never picks a release
    // past Pro's year for them; one the read can't tell is refused with why (ADR-0164 point 19).
    public func checkForUpdates() {
        guard let sparkle else { return }
        guard coverage == .unread else {
            sparkle.checkForUpdates()
            return
        }
        Task {
            await readEdition()
            sparkle.checkForUpdates()
        }
    }

    // The edition as osmatesd decided it; one that can't tell its year keeps the last coverage. A check deferred for
    // want of it runs now, and a new year checks again for what it covers.
    public func cover(_ entitlement: Entitlement) {
        guard let coverage = UpdateCoverage(entitlement), coverage != self.coverage else { return }
        let changedYear = self.coverage != .unread
        self.coverage = coverage
        if changedYear {
            uncovered = nil
        }
        if deferredCheck || changedYear {
            deferredCheck = false
            resetUpdateCycle()
        }
    }

    // Sparkle's delegate, before each check: none runs until osmatesd told the edition, so an update never quietly
    // turns a Pro Mac into Free. A check of its own reads the edition again and runs once it is read; one the person
    // asked for read it just before, so Sparkle shows them why it can't run.
    public func mayCheck(inBackground: Bool) -> Bool {
        guard coverage != .unread else {
            if inBackground {
                deferredCheck = true
                Task { await readEdition() }
            }
            return false
        }
        leftOut = nil
        return true
    }

    // Sparkle's delegate, with its candidates newer than the running build, once or more a check.
    public func offer<Item>(
        _ newer: [Item], released: (Item) -> Date?, version: (Item) -> String, isNewer: (Item, Item) -> Bool
    ) -> UpdateCoverage.Offer<Item> {
        let (offer, left) = coverage.offer(newer, released: released, isNewer: isNewer, anyway: anyway)
        if let left {
            leftOut = UncoveredRelease(version: version(left), released: released(left))
        }
        return offer
    }

    // Sparkle's delegate, once a check ends, found or not.
    public func checkEnded() {
        anyway = false
        uncovered = leftOut
    }

    // Install Anyway: one check the person sees that offers the newest release, which then runs as Free.
    public func installAnyway() {
        guard let sparkle else { return }
        anyway = true
        sparkle.checkForUpdates()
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

    // One read at a time, which every caller waits for.
    private func readEdition() async {
        if let reading {
            await reading.value
            return
        }
        let read = Task {
            guard let readsEdition else { return }
            await readsEdition()
        }
        reading = read
        await read.value
        reading = nil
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
