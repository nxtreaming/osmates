import Foundation
import OSMatesApplication
import OSMatesPresentation
import OSMatesTesting
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1))) struct SoftwareUpdaterTests {
    nonisolated static let token = "dG9rZW4tb2YtdGhlLW1hYy0wMTIzNDU2Nzg5YWJjZGVmZ2g"
    nonisolated static let another = "dG9rZW4tb2YtYW5vdGhlci1saW5rLTAxMjM0NTY3ODlhYmNk"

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

    @Test func theHeaderGoesOnBeforeSparkleStarts() {
        let updater = make()

        updater.start(betaToken: Self.token)

        #expect(sparkle.events == [.headers(["OSMates-Beta-Token": Self.token]), .started])
        #expect(sparkle.isObserved && updater.canCheckForUpdates && updater.startFailure == nil)
    }

    @Test func aMacWithoutATokenStartsSparkleWithoutTheHeader() {
        make().start(betaToken: nil)

        #expect(sparkle.events == [.headers(nil), .started])
    }

    @Test func sparkleStartsOnce() {
        let updater = make()

        updater.start(betaToken: Self.token)
        updater.start(betaToken: Self.another)

        #expect(sparkle.events == [.headers(["OSMates-Beta-Token": Self.token]), .started])
    }

    @Test func aNewTokenReplacesTheHeaderAndResetsTheCycle() {
        let updater = make()
        updater.start(betaToken: Self.token)

        updater.carry(betaToken: Self.another)

        #expect(sparkle.httpHeaders == ["OSMates-Beta-Token": Self.another])
        #expect(sparkle.events.suffix(2) == [.headers(["OSMates-Beta-Token": Self.another]), .reset])
    }

    @Test func noTokenClearsTheHeaderAndResetsTheCycle() {
        let updater = make()
        updater.start(betaToken: Self.token)

        updater.carry(betaToken: nil)

        #expect(sparkle.httpHeaders == nil)
        #expect(sparkle.events.suffix(2) == [.headers(nil), .reset])
    }

    @Test func theSameTokenChangesNothing() {
        let updater = make()
        updater.start(betaToken: Self.token)

        updater.carry(betaToken: Self.token)

        #expect(sparkle.events == [.headers(["OSMates-Beta-Token": Self.token]), .started])
    }

    @Test func aTokenBeforeTheStartIsTheStartsHeaderWithoutAReset() {
        let updater = make()

        updater.carry(betaToken: Self.token)
        updater.start(betaToken: Self.token)

        #expect(sparkle.resets == 0)
        #expect(sparkle.events.last == .started && sparkle.httpHeaders == ["OSMates-Beta-Token": Self.token])
    }

    @Test func aStartSparkleRefusesSaysWhy() {
        sparkle.refusesToStart = true
        let updater = make()

        updater.start(betaToken: Self.token)
        updater.carry(betaToken: Self.another)

        #expect(updater.startFailure == "the EdDSA key could not be decoded")
        #expect(!sparkle.isObserved && !updater.canCheckForUpdates && sparkle.resets == 0)
    }

    @Test func aBuildWithoutSparkleHasNoUpdater() {
        let updater = SoftwareUpdater(sparkle: nil, channel: "beta", suite: suite)

        updater.start(betaToken: Self.token)
        updater.carry(betaToken: Self.another)
        updater.checkForUpdates()

        #expect(!updater.isAvailable && !updater.canCheckForUpdates && updater.startFailure == nil)
        #expect(sparkle.events.isEmpty)
    }

    @Test func theSettingsFollowSparkle() {
        let updater = make()
        updater.start(betaToken: nil)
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
        updater.start(betaToken: nil)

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
        updater.start(betaToken: nil)
        #expect(updater.allowedChannels == [])

        updater.setIncludesBetaVersions(true)

        #expect(updater.includesBetaVersions && updater.allowedChannels == ["beta"])
        #expect(UserDefaults(suiteName: suite)?.bool(forKey: SoftwareUpdater.includesBetaVersionsKey) == true)
        #expect(sparkle.resets == 1)
        #expect(make(channel: nil).includesBetaVersions, "a launch reads the switch")
    }

    @Test func aBetaBuildTakesBetasWithoutTheSwitch() {
        let updater = make(channel: "beta")

        #expect(updater.isBeta && !updater.includesBetaVersions)
        #expect(updater.allowedChannels == ["beta"])
        #expect(make(channel: "").allowedChannels == [] && !make(channel: nil).isBeta)
    }

    @Test func automaticChecksAreChosenOnceSparkleWritesTheKey() {
        defer { clean() }
        let updater = make()
        #expect(!updater.hasChosenAutomaticChecks)

        UserDefaults(suiteName: suite)?.set(false, forKey: SoftwareUpdater.automaticChecksKey)

        #expect(updater.hasChosenAutomaticChecks)
    }
}

// The default channel always, beta with Include beta versions or on a beta build (ADR-0154).
@Suite struct UpdateChannelsTests {
    @Test func aReleaseTakesBetasOnlyWhenThePersonIncludesThem() {
        #expect(UpdateChannels.allowed(includesBetaVersions: false, runningChannel: nil) == [])
        #expect(UpdateChannels.allowed(includesBetaVersions: false, runningChannel: "") == [])
        #expect(UpdateChannels.allowed(includesBetaVersions: true, runningChannel: "") == ["beta"])
    }

    @Test func aBetaBuildTakesBetasWithoutTheSwitch() {
        #expect(UpdateChannels.allowed(includesBetaVersions: false, runningChannel: "beta") == ["beta"])
        #expect(UpdateChannels.allowed(includesBetaVersions: true, runningChannel: "beta") == ["beta"])
    }

    @Test func anotherChannelNameIsNoBeta() {
        #expect(UpdateChannels.allowed(includesBetaVersions: false, runningChannel: "Beta") == [])
        #expect(UpdateChannels.allowed(includesBetaVersions: false, runningChannel: "nightly") == [])
    }
}
