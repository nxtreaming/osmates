import Foundation
import OSMatesApplication
import OSMatesPresentation
import OSMatesTesting
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1))) struct SoftwareUpdaterTests {
    let suite = "com.osmates.tests.updater.\(UUID().uuidString)"
    let sparkle = FakeSparkleUpdater()

    // osmatesd already said this copy has no year of updates, so a check needs no word from it first.
    func make(channel: String? = "beta") -> SoftwareUpdater {
        let updater = SoftwareUpdater(sparkle: sparkle, channel: channel, suite: suite)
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
        let updater = SoftwareUpdater(sparkle: nil, channel: "beta", suite: suite)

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

    @Test func includeBetaVersionsAddsTheChannelAndResetsTheCycle() {
        defer { clean() }
        let updater = make(channel: nil)
        updater.start()
        #expect(!updater.includesBetaVersions && updater.allowedChannels == [])

        updater.setIncludesBetaVersions(true)

        #expect(updater.includesBetaVersions && updater.allowedChannels == ["beta"])
        #expect(UserDefaults(suiteName: suite)?.bool(forKey: SoftwareUpdater.includesBetaVersionsKey) == true)
        #expect(sparkle.resets == 1)
        #expect(make(channel: nil).includesBetaVersions, "a launch reads the switch")
    }

    // A beta build's switch is on until the person turns it off; nothing is written for them.
    @Test func aBetaBuildIncludesBetasUntilThePersonTurnsThemOff() {
        defer { clean() }
        let updater = make(channel: "beta")
        updater.start()
        #expect(updater.isBeta && updater.includesBetaVersions && updater.allowedChannels == ["beta"])
        #expect(UserDefaults(suiteName: suite)?.object(forKey: SoftwareUpdater.includesBetaVersionsKey) == nil)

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

        UserDefaults(suiteName: suite)?.set(true, forKey: SoftwareUpdater.includesBetaVersionsKey)

        #expect(updater.allowedChannels == ["beta"])
        updater.refresh()
        #expect(updater.includesBetaVersions)
    }

    @Test func automaticChecksAreChosenOnceSparkleWritesTheKey() {
        defer { clean() }
        let updater = make()
        #expect(!updater.hasChosenAutomaticChecks)

        UserDefaults(suiteName: suite)?.set(false, forKey: SoftwareUpdater.automaticChecksKey)

        #expect(updater.hasChosenAutomaticChecks)
    }
}

// The default channel always, and beta while Include beta versions is on (ADR-0216).
@Suite struct UpdateChannelsTests {
    @Test func betasOnlyWhileTheSwitchIsOn() {
        #expect(UpdateChannels.allowed(includesBetaVersions: false) == [])
        #expect(UpdateChannels.allowed(includesBetaVersions: true) == ["beta"])
    }
}
