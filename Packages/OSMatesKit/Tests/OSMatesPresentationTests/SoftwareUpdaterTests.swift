import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1))) struct SoftwareUpdaterTests {
    let suite = "com.osmates.tests.updater.\(UUID().uuidString)"
    let sparkle = FakeSparkleUpdater()

    // osmatesd already said this copy has no year of updates, so a check needs no word from it first.
    func make(channel: String? = "beta") -> SoftwareUpdater {
        let updater = SoftwareUpdater(sparkle: sparkle, channel: channel, running: "0.3.0", suite: suite)
        updater.cover(.beta)
        return updater
    }

    func clean() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    @Test func sparkleStartsOnce() {
        let updater = make()

        updater.start()
        updater.start()

        #expect(sparkle.events == [.started])
        #expect(sparkle.isObserved && updater.canCheckForUpdates && updater.startFailure == nil)
    }

    @Test func aStartSparkleRefusesSaysWhy() {
        defer { clean() }
        sparkle.refusesToStart = true
        let updater = make()

        updater.start()
        updater.setIncludesBetaVersions(false)

        #expect(updater.startFailure == "the EdDSA key could not be decoded")
        #expect(!sparkle.isObserved && !updater.canCheckForUpdates && sparkle.resets == 0)
    }

    @Test func aBuildWithoutSparkleHasNoUpdater() {
        let updater = SoftwareUpdater(sparkle: nil, channel: "beta", running: "0.3.0", suite: suite)

        updater.start()
        updater.checkForUpdates()

        #expect(!updater.isAvailable && !updater.canCheckForUpdates && updater.startFailure == nil)
        #expect(sparkle.events.isEmpty)
    }

    @Test func theSettingsFollowSparkle() {
        let updater = make()
        updater.start()
        let checked = Date(timeIntervalSince1970: 1_793_500_000)

        sparkle.change {
            $0.automaticallyChecksForUpdates = true
            $0.allowsAutomaticUpdates = true
            $0.lastUpdateCheckDate = checked
            $0.canCheckForUpdates = false
        }

        #expect(updater.automaticallyChecksForUpdates && updater.allowsAutomaticUpdates)
        #expect(updater.lastUpdateCheckDate == checked && !updater.canCheckForUpdates)
    }

    @Test func theSwitchesSetSparkle() {
        let updater = make()
        updater.start()

        updater.setAutomaticallyChecksForUpdates(true)
        updater.setAutomaticallyDownloadsUpdates(true)
        updater.checkForUpdates()

        #expect(sparkle.automaticallyChecksForUpdates && sparkle.automaticallyDownloadsUpdates)
        #expect(updater.automaticallyChecksForUpdates && updater.automaticallyDownloadsUpdates)
        #expect(sparkle.events.last == .checked)
    }

    // A notification's click that launched the app: Sparkle shows the update once it starts.
    @Test func aCheckBeforeSparkleStartsRunsAtTheStart() {
        let updater = make()

        updater.checkForUpdates()
        #expect(sparkle.events.isEmpty)
        updater.start()

        #expect(sparkle.events == [.started, .checked])
    }

    // ADR-0240: osmatesd reads the skipped build from the app's defaults.
    @Test func aSkipIsKeptUntilTheNextAnswer() {
        defer { clean() }
        let updater = make()
        let defaults = UserDefaults(suiteName: suite)

        updater.answered(skipping: "0.4.0")
        #expect(defaults?.string(forKey: UpdatePreferences.skippedVersionKey) == "0.4.0")
        updater.answered(skipping: nil)
        #expect(defaults?.object(forKey: UpdatePreferences.skippedVersionKey) == nil)
    }

    // ADR-0240: the update Sparkle holds, else osmatesd's release while Sparkle's keys would offer it.
    @Test func theUpdateItemShowsWhatSparkleWouldInstall() {
        defer { clean() }
        let updater = make()
        let told = ReleaseOffer(version: "0.4.0", build: "0.4.0", channel: "beta")
        let held = ReleaseOffer(version: "0.4.1", build: "0.4.1", channel: "beta")
        updater.told(told)
        #expect(updater.available == nil, "before Sparkle reads its keys")

        updater.start()
        sparkle.change { $0.automaticallyChecksForUpdates = true }
        #expect(updater.available == told)
        updater.hold(held)
        #expect(updater.available == held)
        updater.setIncludesBetaVersions(false)
        #expect(updater.available == nil, "a held beta while betas are off")
        updater.setIncludesBetaVersions(true)
        updater.hold(nil)
        updater.answered(skipping: "0.4.0")
        #expect(updater.available == nil, "a skip hides it at once")
        updater.answered(skipping: nil)
        updater.setIncludesBetaVersions(false)
        #expect(updater.available == nil, "a beta while betas are off")
        updater.setIncludesBetaVersions(true)
        sparkle.change { $0.automaticallyChecksForUpdates = false }
        #expect(updater.available == nil, "checks off")
        sparkle.change { $0.automaticallyChecksForUpdates = true }
        updater.told(nil)
        #expect(updater.available == nil, "osmatesd withdrew it")
    }

    // A Debug osmatesd reads the test feed, so the item shows without Sparkle (ADR-0240 point 7).
    @Test func aBuildWithoutSparkleShowsOsmatesdsRelease() {
        let updater = SoftwareUpdater(sparkle: nil, channel: "beta", running: "0.3.0", suite: suite)
        let told = ReleaseOffer(version: "0.4.0", build: "0.4.0", channel: "beta")

        updater.told(told)

        #expect(updater.available == told)
    }

    // Until the update is finished, the earlier osmatesd still tells the release this app is (ADR-0093).
    @Test func theInstalledReleaseIsNoUpdate() {
        let updater = SoftwareUpdater(sparkle: nil, channel: "beta", running: "0.4.0", suite: suite)

        updater.told(ReleaseOffer(version: "0.4.0", build: "0.4.0", channel: "beta"))

        #expect(updater.available == nil)
    }

    @Test func includeBetaVersionsAddsTheChannelAndResetsTheCycle() {
        defer { clean() }
        let updater = make(channel: nil)
        updater.start()
        #expect(!updater.includesBetaVersions && updater.allowedChannels == [])

        updater.setIncludesBetaVersions(true)

        #expect(updater.includesBetaVersions && updater.allowedChannels == ["beta"])
        #expect(UserDefaults(suiteName: suite)?.bool(forKey: UpdateChannels.includesBetaVersionsKey) == true)
        #expect(sparkle.resets == 1)
        #expect(make(channel: nil).includesBetaVersions, "a launch reads the switch")
    }

    // A beta build's switch is on until the person turns it off; nothing is written for them.
    @Test func aBetaBuildIncludesBetasUntilThePersonTurnsThemOff() {
        defer { clean() }
        let updater = make(channel: "beta")
        updater.start()
        #expect(updater.isBeta && updater.includesBetaVersions && updater.allowedChannels == ["beta"])
        #expect(UserDefaults(suiteName: suite)?.object(forKey: UpdateChannels.includesBetaVersionsKey) == nil)

        updater.setIncludesBetaVersions(false)

        #expect(!updater.includesBetaVersions && updater.allowedChannels == [])
        #expect(sparkle.resets == 1)
        #expect(!make(channel: "beta").includesBetaVersions, "a launch keeps the person's choice")
    }

    // The default is read, not stored: a release installed over a beta reads off unless the person chose.
    @Test func aReleaseReadsTheSwitchOffUnlessThePersonTurnedItOn() {
        defer { clean() }
        #expect(make(channel: "beta").includesBetaVersions)
        #expect(!make(channel: nil).includesBetaVersions && !make(channel: "").includesBetaVersions)
        #expect(!make(channel: "Beta").isBeta && !make(channel: "nightly").includesBetaVersions)
    }

    // A value written while OSMates runs, by a profile or `defaults`, counts at Sparkle's next check and in the pane.
    @Test func sparkleReadsTheSwitchAtEachCheck() {
        defer { clean() }
        let updater = make(channel: nil)
        updater.start()

        UserDefaults(suiteName: suite)?.set(true, forKey: UpdateChannels.includesBetaVersionsKey)

        #expect(updater.allowedChannels == ["beta"])
        updater.refresh()
        #expect(updater.includesBetaVersions)
    }
}

// The default channel always, and beta while Include beta versions is on (ADR-0216).
@Suite struct UpdateChannelsTests {
    @Test func betasOnlyWhileTheSwitchIsOn() {
        #expect(UpdateChannels.allowed(includesBetaVersions: false) == [])
        #expect(UpdateChannels.allowed(includesBetaVersions: true) == ["beta"])
    }
}
