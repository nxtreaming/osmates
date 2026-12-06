import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Sparkle offers a Pro Mac only the releases its years of updates cover; one past them or between two comes only through
// Install Anyway, and a build without the private package, Team and Free are never limited (ADR-0164 point 19).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct UpdateCoverageTests {
    struct Release: Equatable {
        var version: Int
        var released: Date?
    }

    static let day: TimeInterval = 86_400
    static let end = Date(timeIntervalSince1970: 1_800_000_000)
    // The account starts a license's first year at 0.
    static let year = [UpdateWindow(from: Date(timeIntervalSince1970: 0), until: end)]
    static let before = Release(version: 12, released: end.addingTimeInterval(-30 * day))
    static let onTheDay = Release(version: 13, released: end)
    static let after = Release(version: 14, released: end.addingTimeInterval(1))
    static let later = Release(version: 15, released: end.addingTimeInterval(60 * day))
    static let undated = Release(version: 16, released: nil)

    func offer(_ coverage: UpdateCoverage, _ releases: [Release], anyway: Bool = false)
        -> (offer: UpdateCoverage.Offer<Release>, uncovered: Release?)
    {
        coverage.offer(releases, running: "10", build: { "\($0.version)" }, released: \.released, anyway: anyway)
    }

    func item(_ offer: UpdateCoverage.Offer<Release>) -> Release? {
        guard case .item(let release) = offer else { return nil }
        return release
    }

    func picksItself(_ offer: UpdateCoverage.Offer<Release>) -> Bool {
        guard case .sparklesPick = offer else { return false }
        return true
    }

    @Test func proIsOfferedTheNewestReleaseOfItsYear() {
        let (offer, uncovered) = offer(.within(Self.year), [Self.later, Self.before, Self.onTheDay, Self.after])

        #expect(item(offer) == Self.onTheDay)
        #expect(uncovered == Self.later)
    }

    @Test func aYearWithNoNewerReleaseOffersNothing() {
        let (offer, uncovered) = offer(.within(Self.year), [Self.after, Self.undated])

        guard case .nothing = offer else {
            Issue.record("offered \(offer)")
            return
        }
        #expect(uncovered == Self.undated, "a release without a date is past the year")
    }

    @Test func installAnywayLetsSparklePickTheNewest() {
        let (offer, uncovered) = offer(.within(Self.year), [Self.before, Self.later], anyway: true)

        #expect(picksItself(offer) && uncovered == Self.later)
    }

    // A renewal paid after the year ended: a release dated in between is left out as one past the year is, and one
    // dated within the new year is offered (decided 2026-11-28).
    @Test func aReleaseBetweenALateRenewalAndTheYearBeforeIsLeftOut() {
        let renewed = Self.end.addingTimeInterval(50 * Self.day)
        let windows = Self.year + [UpdateWindow(from: renewed, until: renewed.addingTimeInterval(365 * Self.day))]
        let coverage = UpdateCoverage.within(windows)
        let inTheGap = Release(version: 14, released: Self.end.addingTimeInterval(20 * Self.day))
        let renewedOn = Release(version: 15, released: renewed)
        let between = EditionLapse.releaseBetweenUpdates(ended: Self.end, renewed: renewed)

        let (gapOnly, uncovered) = offer(coverage, [inTheGap, Self.before])
        #expect(item(gapOnly) == Self.before && uncovered == inTheGap)
        #expect(coverage.lapse(released: inTheGap.released) == between)

        let (newer, none) = offer(coverage, [inTheGap, renewedOn, Self.before])
        #expect(item(newer) == renewedOn)
        #expect(none == nil, "the newest is covered, so nothing waits for Install Anyway")
        #expect(coverage.lapse(released: renewedOn.released) == nil)

        let (anyway, left) = offer(coverage, [inTheGap], anyway: true)
        #expect(picksItself(anyway) && left == inTheGap)
        #expect(UpdateCoverage(.pro(updateWindows: windows)) == coverage)
        #expect(UpdateCoverage(.free(.account, lapse: between)) == .every, "a build in the gap has nothing to lose")
    }

    @Test func aLapseNamesWhyAReleaseIsLeftOut() {
        let coverage = UpdateCoverage.within(Self.year)
        #expect(coverage.lapse(released: Self.onTheDay.released) == nil)
        #expect(coverage.lapse(released: Self.after.released) == .releaseAfterUpdates(updatesThrough: Self.end))
        #expect(coverage.lapse(released: nil) == .releaseAfterUpdates(updatesThrough: Self.end))
        #expect(coverage.lapse(released: Self.end.addingTimeInterval(-3_000 * Self.day)) == nil, "before the purchase")
        #expect(UpdateCoverage.every.lapse(released: Self.after.released) == nil)
    }

    // A token cut to fit the service's signing budget leaves out the oldest year, so its first lists a later start.
    @Test func aReleaseBeforeTheOldestListedYearIsLeftOut() {
        let renewed = Self.end.addingTimeInterval(-100 * Self.day)
        let coverage = UpdateCoverage.within([UpdateWindow(from: renewed, until: Self.end)])
        let older = Release(version: 11, released: renewed - 1)
        #expect(coverage.lapse(released: older.released) == .releaseBeforeListedUpdates(from: renewed))
        #expect(coverage.lapse(released: renewed) == nil)
        let newer = Release(version: 12, released: renewed)
        let (offer, uncovered) = offer(coverage, [older, newer])
        #expect(item(offer) == newer && uncovered == nil)
        let lapse = EditionLapse.releaseBeforeListedUpdates(from: renewed)
        #expect(UpdateCoverage(.free(.account, lapse: lapse)) == .every)
    }

    // Sparkle's candidates and osmatesd's feed alike: a release no newer than the running build counts for nothing.
    @Test func onlyAReleasePastTheRunningBuildCounts() {
        let (offer, uncovered) = UpdateCoverage.within(Self.year).offer(
            [Self.before, Self.later], running: "12", build: { "\($0.version)" }, released: \.released, anyway: false)
        guard case .nothing = offer else {
            Issue.record("offered \(offer)")
            return
        }
        #expect(uncovered == Self.later)
    }

    @Test func withoutAYearSparklePicksAsItDoes() {
        for coverage in [UpdateCoverage.every, .unread] {
            let (offer, uncovered) = offer(coverage, [Self.before, Self.later])
            #expect(picksItself(offer) && uncovered == nil, "\(coverage)")
        }
    }

    @Test func onlyProsYearLimitsTheUpdates() {
        let team = Entitlement(edition: .team, basis: .account, features: Set(EditionFeature.allCases))
        #expect(UpdateCoverage(.pro(updateWindows: Self.year)) == .within(Self.year))
        #expect(UpdateCoverage(.free(.builtFromSource)) == .every)
        #expect(UpdateCoverage(.beta) == .every)
        #expect(UpdateCoverage(team) == .every)
        #expect(UpdateCoverage(.free(.account)) == .every)
        #expect(UpdateCoverage(.free(.account, lapse: .ended(on: Self.end))) == .every)
        #expect(UpdateCoverage(.free(.account, lapse: .releaseAfterUpdates(updatesThrough: Self.end))) == .every)
        #expect(UpdateCoverage(.free(.account, lapse: .unconfirmed(since: Self.end))) == nil)
        #expect(UpdateCoverage(.free(.account, lapse: .unreadable)) == nil)
        #expect(UpdateCoverage(.free(.account, lapse: .macLimit(holders: ["Studio"]))) == nil)
        #expect(UpdateCoverage(.free(.account, lapse: .removedFromAccount(on: Self.end))) == nil)
        #expect(UpdateCoverage(.free(.account, lapse: .accountLocked)) == nil)
    }

    // Pro bought before 1.0 has no windows until 1.0's date starts its year, so Sparkle offers it every release, betas
    // included, as any account without a year (ADR-0222).
    @Test func proWhoseYearWaitsIsOfferedEveryRelease() {
        let waiting = Entitlement.pro(validThrough: Self.end, updatesFrom: "1.0.0")
        #expect(UpdateCoverage(waiting) == .every)
        let (offer, uncovered) = offer(.every, [Self.later, Self.before, Self.undated])
        #expect(picksItself(offer) && uncovered == nil)
    }

    // The coverage rule the offers follow is the one that keeps Pro on a release (Entitlement.covers).
    @Test func theOfferFollowsTheRuleThatKeepsPro() {
        let pro = Entitlement.pro(updateWindows: Self.year)
        for release in [Self.before, Self.onTheDay, Self.after, Self.later] {
            let (offer, _) = offer(.within(Self.year), [release])
            #expect((item(offer) != nil) == pro.covers(released: release.released), "\(release)")
        }
    }

    func updater(_ sparkle: FakeSparkleUpdater = FakeSparkleUpdater(), channel: String? = nil) -> SoftwareUpdater {
        SoftwareUpdater(
            sparkle: sparkle, channel: channel, running: "0.3.0",
            suite: "com.osmates.tests.coverage.\(UUID().uuidString)")
    }

    // Only osmatesd knows whether the build carries the account client, so no build checks before it answers, a beta
    // before 1.0.0 included.
    @Test(arguments: [nil, "", "beta"])
    func noBuildChecksBeforeOsmatesdAnswers(channel: String?) {
        let updater = updater(channel: channel)
        #expect(updater.coverage == .unread)
        #expect(!updater.mayCheck(inBackground: false))
        #expect(SoftwareUpdater(sparkle: nil, channel: channel, running: "0.3.0").coverage == .unread)
    }

    // A beta with the account client keeps to its account's year of updates, as a release does.
    @Test func aBetaWithAnAccountKeepsToItsYearOfUpdates() {
        let updater = updater(channel: "beta")
        updater.cover(.pro(updateWindows: Self.year))
        #expect(updater.mayCheck(inBackground: true))
        let offer = updater.offer(
            [Self.later, Self.before], running: "10", build: { "\($0.version)" }, released: \.released,
            version: { "1.\($0.version).0" })
        #expect(item(offer) == Self.before)
    }

    // A beta without it has no year once osmatesd says so, and Sparkle picks as it does.
    @Test func aBetaWithoutAnAccountHasNoYearOnceOsmatesdSaysSo() {
        let updater = updater(channel: "beta")
        updater.cover(.beta)
        #expect(updater.coverage == .every && updater.mayCheck(inBackground: true))
        let offer = updater.offer(
            [Self.later, Self.before], running: "10", build: { "\($0.version)" }, released: \.released,
            version: { "1.\($0.version).0" })
        #expect(picksItself(offer))
    }

    // A reset would wait a day from the refused check, so it runs again at once, also one the person asked for.
    @Test(arguments: [true, false])
    func aRefusedCheckRunsAgainOnceTheEditionIsRead(inBackground: Bool) {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start()

        #expect(!updater.mayCheck(inBackground: inBackground))
        #expect(sparkle.events == [.started])

        updater.cover(.pro(updateWindows: Self.year))
        #expect(updater.coverage == .within(Self.year))
        #expect(sparkle.events == [.started, .checkedInBackground])
        #expect(updater.mayCheck(inBackground: true))
    }

    // Sparkle ignores the call while a session runs, as while it schedules its next check after the refused one.
    @Test func aDeferredCheckWaitsUntilSparkleCanCheck() {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start()
        #expect(!updater.mayCheck(inBackground: true))
        sparkle.canCheckForUpdates = false

        updater.cover(.pro(updateWindows: Self.year))
        #expect(sparkle.events == [.started])

        sparkle.change { $0.canCheckForUpdates = true }
        sparkle.change { $0.canCheckForUpdates = true }
        #expect(sparkle.events == [.started, .checkedInBackground])
    }

    // A deferred check that the person's read started first would make Sparkle ignore theirs.
    @Test func thePersonsCheckReplacesTheDeferredOne() async throws {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start()
        #expect(!updater.mayCheck(inBackground: true))
        let account = AccountModel(source: FakeEditionSource(.pro(updateWindows: Self.year)), updater: updater)

        updater.checkForUpdates()
        try await eventually(timeout: .seconds(5)) { sparkle.events.contains(.checked) }
        #expect(sparkle.events == [.started, .checked])
        #expect(updater.coverage == .within(Self.year))
        withExtendedLifetime(account) {}
    }

    // The person's check reads the edition first, through the account model, and never lets Sparkle pick past the year.
    @Test func aCheckThePersonAsksForReadsTheEditionFirst() async throws {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start()
        let source = FakeEditionSource(.pro(updateWindows: Self.year))
        let account = AccountModel(source: source, updater: updater)

        updater.checkForUpdates()
        #expect(!sparkle.events.contains(.checked) && source.reads == 0, "Sparkle checks after the read")
        try await eventually(timeout: .seconds(5)) { sparkle.events.contains(.checked) }
        #expect(source.reads == 1 && updater.coverage == .within(Self.year))
        #expect(updater.mayCheck(inBackground: false))
        let offer = updater.offer(
            [Self.later, Self.before], running: "10", build: { "\($0.version)" }, released: \.released,
            version: { "\($0.version)" })
        #expect(item(offer) == Self.before)
        withExtendedLifetime(account) {}
    }

    @Test func aCheckThePersonAsksForThatTheReadCantTellIsRefused() async throws {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start()
        let source = FakeEditionSource()
        source.fail(with: ServiceError.launchFailed("osmatesd"))
        let account = AccountModel(source: source, updater: updater)

        updater.checkForUpdates()
        try await eventually(timeout: .seconds(5)) { sparkle.events.contains(.checked) }
        #expect(source.reads == 1 && updater.coverage == .unread)
        #expect(!updater.mayCheck(inBackground: false), "Sparkle shows the person why")
        #expect(source.reads == 1, "the check read just before")

        source.set(.free(.account, lapse: .unconfirmed(since: Self.end)))
        updater.checkForUpdates()
        try await eventually(timeout: .seconds(5)) { sparkle.events.count { $0 == .checked } == 2 }
        #expect(source.reads == 2 && !updater.mayCheck(inBackground: false), "nor can a lapse that hides its year")
        withExtendedLifetime(account) {}
    }

    @Test func aCheckTellsTheNewestReleaseTheYearLeftOut() {
        let updater = updater()
        updater.cover(.pro(updateWindows: Self.year))

        #expect(updater.mayCheck(inBackground: true))
        let offer = updater.offer(
            [Self.later, Self.before], running: "10", build: { "\($0.version)" }, released: \.released,
            version: { "1.\($0.version).0" })
        #expect(item(offer) == Self.before)
        #expect(updater.uncovered == nil, "not before the check ends")
        updater.checkEnded()
        #expect(updater.uncovered == UncoveredRelease(version: "1.15.0", released: Self.later.released))

        #expect(updater.mayCheck(inBackground: true))
        _ = updater.offer(
            [Self.before], running: "10", build: { "\($0.version)" }, released: \.released,
            version: { "1.\($0.version).0" })
        updater.checkEnded()
        #expect(updater.uncovered == nil)
    }

    @Test func installAnywayChecksOnceForTheNewest() {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start()
        updater.cover(.pro(updateWindows: Self.year))

        updater.installAnyway()
        #expect(sparkle.events.last == .checked)
        #expect(updater.mayCheck(inBackground: false))
        let anyway = updater.offer(
            [Self.later], running: "10", build: { "\($0.version)" }, released: \.released,
            version: { "\($0.version)" })
        #expect(picksItself(anyway))
        updater.checkEnded()

        #expect(updater.mayCheck(inBackground: true))
        let next = updater.offer(
            [Self.later], running: "10", build: { "\($0.version)" }, released: \.released,
            version: { "\($0.version)" })
        guard case .nothing = next else {
            Issue.record("the next check offered \(next)")
            return
        }
    }

    // A renewal moves the year: Sparkle checks again, and a lapse that can't tell its year keeps the last one.
    @Test func aNewYearChecksAgainAndAnUnknownOneKeepsTheLast() {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start()
        updater.cover(.pro(updateWindows: Self.year))
        let resets = sparkle.resets

        updater.cover(.free(.account, lapse: .unconfirmed(since: Self.end)))
        #expect(updater.coverage == .within(Self.year) && sparkle.resets == resets)

        let renewed = [UpdateWindow(from: Self.year[0].from, until: Self.end.addingTimeInterval(365 * Self.day))]
        updater.cover(.pro(updateWindows: renewed))
        #expect(updater.coverage == .within(renewed) && sparkle.resets == resets + 1)

        updater.cover(.pro(updateWindows: renewed))
        #expect(sparkle.resets == resets + 1)
    }
}
