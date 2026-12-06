import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Sparkle never asks whether to check: the app's Info.plist turns checks on from the first launch (ADR-0236).
@MainActor
@Observable
public final class SoftwareUpdater {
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
    // A scheduled check's update, which Sparkle holds until the person asks for it.
    private var held: ReleaseOffer?
    // osmatesd's, from its update notice.
    private var released: ReleaseOffer?
    private var skipped: String?
    // Reads the edition again, which comes back through `cover(_:)`; the account model sets it.
    @ObservationIgnored public var readsEdition: (@MainActor () async -> Void)?

    @ObservationIgnored private let sparkle: (any SparkleUpdater)?
    // The app's CFBundleVersion.
    @ObservationIgnored private let running: String
    // nil is the app's own defaults, as `UserDefaults.standard`.
    @ObservationIgnored private let suite: String?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var checksOnStart = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var deferredCheck = false
    @ObservationIgnored private var anyway = false
    @ObservationIgnored private var leftOut: UncoveredRelease?
    @ObservationIgnored private var reading: Task<Void, Never>?

    // `channel` is the build's OSMatesReleaseChannel.
    public init(sparkle: (any SparkleUpdater)?, channel: String?, running: String, suite: String? = nil) {
        self.sparkle = sparkle
        self.running = running
        self.suite = suite
        isAvailable = sparkle != nil
        isBeta = channel == UpdateChannels.beta
        includesBetaVersions = Self.includesBetaVersions(suite: suite, isBeta: isBeta)
        skipped = UserDefaults(suiteName: suite)?.string(forKey: UpdatePreferences.skippedVersionKey)
    }

    public var available: ReleaseOffer? {
        // A Debug build has no Sparkle and shows the test feed's release (ADR-0240 point 7).
        let checks: UpdateStatus.Checks = !isAvailable || automaticallyChecksForUpdates ? .on : .off
        let preferences = UpdatePreferences(
            checks: checks, includesBetaVersions: includesBetaVersions, skipped: skipped)
        // An osmatesd that waits for the update's finish still tells the release this app already is (ADR-0093).
        let release = held ?? released.flatMap { UpdateCoverage.isNewer($0.build, than: running) ? $0 : nil }
        return release.flatMap { preferences.shows($0) ? $0 : nil }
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
        if checksOnStart {
            checksOnStart = false
            checkForUpdates()
        }
    }

    // Sparkle's delegate asks before each check, so a value a profile or `defaults` wrote counts at the next one.
    public var allowedChannels: Set<String> {
        UpdateChannels.allowed(includesBetaVersions: Self.includesBetaVersions(suite: suite, isBeta: isBeta))
    }

    // A check the person asks for before osmatesd told the edition reads it first, so Sparkle never picks a release
    // past Pro's year for them; one the read can't tell is refused with why (ADR-0164 point 19).
    public func checkForUpdates() {
        guard let sparkle else { return }
        // A notification's click can launch the app before Sparkle starts, which ignores a check until then.
        guard isStarted else {
            checksOnStart = true
            return
        }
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

    // Sparkle's delegate, with the appcast's items it kept, once or more a check; `version` is the one About shows.
    public func offer<Item>(
        _ items: [Item], running: String, build: (Item) -> String, released: (Item) -> Date?,
        version: (Item) -> String
    ) -> UpdateCoverage.Offer<Item> {
        let (offer, left) = coverage.offer(
            items, running: running, build: build, released: released, anyway: anyway)
        if let left {
            leftOut = UncoveredRelease(version: version(left), released: released(left))
        }
        return offer
    }

    // Sparkle's delegate: a skip hides that version from osmatesd too, until the person's next answer (ADR-0240).
    public func answered(skipping build: String?) {
        UserDefaults(suiteName: suite)?.set(build, forKey: UpdatePreferences.skippedVersionKey)
        skipped = build
    }

    // Sparkle's driver delegate: nil once the person looked at it or the session ended.
    public func hold(_ release: ReleaseOffer?) {
        held = release
    }

    public func told(_ release: ReleaseOffer?) {
        released = release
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
        UserDefaults(suiteName: suite)?.set(on, forKey: UpdateChannels.includesBetaVersionsKey)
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
        let key = UpdateChannels.includesBetaVersionsKey
        guard let defaults = UserDefaults(suiteName: suite), defaults.object(forKey: key) != nil else { return isBeta }
        return defaults.bool(forKey: key)
    }
}

// A release this Mac's years of updates leave out, which Settings > Updates explains.
public struct UncoveredRelease: Equatable, Sendable {
    public var version: String
    public var released: Date?

    public init(version: String, released: Date?) {
        self.version = version
        self.released = released
    }
}
