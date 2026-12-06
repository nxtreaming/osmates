import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Sparkle never asks whether to check: the app's Info.plist turns checks on from the first launch (ADR-0236).
@MainActor
@Observable
public final class SoftwareUpdater {
    public static let includesBetaVersionsKey = "includesBetaVersions"

    public let isAvailable: Bool
    // A beta's release built it: Include beta versions is on until the person turns it off (ADR-0216).
    public let isBeta: Bool
    // Sparkle's reason, in a release built wrong.
    public private(set) var startFailure: String?
    public private(set) var canCheckForUpdates = false
    public private(set) var allowsAutomaticUpdates = false
    public private(set) var lastUpdateCheckDate: Date?
    public private(set) var automaticallyChecksForUpdates = false
    public private(set) var automaticallyDownloadsUpdates = false
    public private(set) var includesBetaVersions: Bool
    // What osmatesd last said of this Mac's year of updates (ADR-0164 point 10). No version or channel tells it: only
    // osmatesd knows whether it carries the account client, which decides on any version (ADR-0164 point 5).
    public private(set) var coverage = UpdateCoverage.unread
    // The newest release the last check left out for the year.
    public private(set) var uncovered: UncoveredRelease?
    // Reads the edition again, which comes back through `cover(_:)`; the account model sets it.
    @ObservationIgnored public var readsEdition: (@MainActor () async -> Void)?

    @ObservationIgnored private let sparkle: (any SparkleUpdater)?
    // nil is the app's own defaults, as `UserDefaults.standard`.
    @ObservationIgnored private let suite: String?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var deferredCheck = false
    @ObservationIgnored private var anyway = false
    @ObservationIgnored private var leftOut: UncoveredRelease?
    @ObservationIgnored private var reading: Task<Void, Never>?

    // `channel` is the build's OSMatesReleaseChannel.
    public init(sparkle: (any SparkleUpdater)?, channel: String?, suite: String? = nil) {
        self.sparkle = sparkle
        self.suite = suite
        isAvailable = sparkle != nil
        isBeta = channel == UpdateChannels.beta
        includesBetaVersions = Self.includesBetaVersions(suite: suite, isBeta: isBeta)
    }

    // Not in init: a `--register-daemon` run schedules no check.
    public func start() {
        guard let sparkle, !isStarted else { return }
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

    // Sparkle's delegate asks before each check, so a value a profile or `defaults` wrote counts at the next one.
    public var allowedChannels: Set<String> {
        UpdateChannels.allowed(includesBetaVersions: Self.includesBetaVersions(suite: suite, isBeta: isBeta))
    }

    // A check the person asks for before osmatesd told the edition reads it first, so Sparkle never picks a release
    // past Pro's year for them; one the read can't tell is refused with why (ADR-0164 point 19).
    public func checkForUpdates() {
        guard let sparkle else { return }
        guard coverage == .unread else {
            sparkle.checkForUpdates()
            return
        }
        // The read would start a deferred check first, and Sparkle ignores theirs while that one runs.
        deferredCheck = false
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
        if deferredCheck {
            runDeferredCheck()
        } else if changedYear {
            resetUpdateCycle()
        }
    }

    // Sparkle's delegate, before each check: none runs until osmatesd told the edition, so an update never quietly
    // turns a Pro Mac into Free. A refused check runs again once the edition is read: Sparkle's own reads it again, and
    // one the person asked for read it just before, so Sparkle shows them why it can't run.
    public func mayCheck(inBackground: Bool) -> Bool {
        guard coverage != .unread else {
            deferredCheck = true
            if inBackground {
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
        includesBetaVersions = Self.includesBetaVersions(suite: suite, isBeta: isBeta)
        guard let sparkle else { return }
        canCheckForUpdates = sparkle.canCheckForUpdates
        allowsAutomaticUpdates = sparkle.allowsAutomaticUpdates
        lastUpdateCheckDate = sparkle.lastUpdateCheckDate
        automaticallyChecksForUpdates = sparkle.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = sparkle.automaticallyDownloadsUpdates
        runDeferredCheck()
    }

    // A reset would wait a day from the refused check; Sparkle ignores this mid-session, whose end calls refresh().
    private func runDeferredCheck() {
        guard deferredCheck, coverage != .unread, let sparkle, sparkle.canCheckForUpdates else { return }
        deferredCheck = false
        sparkle.checkForUpdatesInBackground()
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

    // Sparkle refuses a reset before its start, which reads the channels anyway.
    private func resetUpdateCycle() {
        guard isStarted else { return }
        sparkle?.resetUpdateCycleAfterShortDelay()
    }

    // The person's choice, else on in a beta build. Read, never written for them, so a tester who never chose reads off
    // once a release is installed (ADR-0216).
    private static func includesBetaVersions(suite: String?, isBeta: Bool) -> Bool {
        guard let defaults = UserDefaults(suiteName: suite), defaults.object(forKey: includesBetaVersionsKey) != nil
        else { return isBeta }
        return defaults.bool(forKey: includesBetaVersionsKey)
    }
}

// The default channel always, and beta while Include beta versions is on (ADR-0083 point 5, ADR-0216).
public enum UpdateChannels {
    public static let beta = "beta"

    public static func allowed(includesBetaVersions: Bool) -> Set<String> {
        includesBetaVersions ? [beta] : []
    }
}
