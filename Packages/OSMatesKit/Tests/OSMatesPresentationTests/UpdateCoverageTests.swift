import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Sparkle offers a Pro Mac only the releases its year of updates covers; one past it comes only through Install Anyway,
// and a build without the private package, Team and Free are never limited (ADR-0164 point 19).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct UpdateCoverageTests {
    struct Release: Equatable {
        var version: Int
        var released: Date?
    }

    static let day: TimeInterval = 86_400
    static let end = Date(timeIntervalSince1970: 1_800_000_000)
    static let before = Release(version: 12, released: end.addingTimeInterval(-30 * day))
    static let onTheDay = Release(version: 13, released: end)
    static let after = Release(version: 14, released: end.addingTimeInterval(1))
    static let later = Release(version: 15, released: end.addingTimeInterval(60 * day))
    static let undated = Release(version: 16, released: nil)

    func offer(_ coverage: UpdateCoverage, _ releases: [Release], anyway: Bool = false)
        -> (offer: UpdateCoverage.Offer<Release>, uncovered: Release?)
    {
        coverage.offer(releases, released: \.released, isNewer: { $0.version > $1.version }, anyway: anyway)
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
        let (offer, uncovered) = offer(.through(Self.end), [Self.later, Self.before, Self.onTheDay, Self.after])

        #expect(item(offer) == Self.onTheDay)
        #expect(uncovered == Self.later)
    }

    @Test func aYearWithNoNewerReleaseOffersNothing() {
        let (offer, uncovered) = offer(.through(Self.end), [Self.after, Self.undated])

        guard case .nothing = offer else {
            Issue.record("offered \(offer)")
            return
        }
        #expect(uncovered == Self.undated, "a release without a date is past the year")
    }

    @Test func installAnywayLetsSparklePickTheNewest() {
        let (offer, uncovered) = offer(.through(Self.end), [Self.before, Self.later], anyway: true)

        #expect(picksItself(offer) && uncovered == Self.later)
    }

    @Test func withoutAYearSparklePicksAsItDoes() {
        for coverage in [UpdateCoverage.every, .unread] {
            let (offer, uncovered) = offer(coverage, [Self.before, Self.later])
            #expect(picksItself(offer) && uncovered == nil, "\(coverage)")
        }
    }

    @Test func onlyProsYearLimitsTheUpdates() {
        let team = Entitlement(edition: .team, basis: .account, features: Set(EditionFeature.allCases))
        #expect(UpdateCoverage(.pro(updatesThrough: Self.end)) == .through(Self.end))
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

    // The coverage rule the offers follow is the one that keeps Pro on a release (Entitlement.covers).
    @Test func theOfferFollowsTheRuleThatKeepsPro() {
        let pro = Entitlement.pro(updatesThrough: Self.end)
        for release in [Self.before, Self.onTheDay, Self.after, Self.later] {
            let (offer, _) = offer(.through(Self.end), [release])
            #expect((item(offer) != nil) == pro.covers(released: release.released), "\(release)")
        }
    }

    func updater(_ sparkle: FakeSparkleUpdater = FakeSparkleUpdater(), channel: String? = nil) -> SoftwareUpdater {
        SoftwareUpdater(sparkle: sparkle, channel: channel, suite: "com.osmates.tests.coverage.\(UUID().uuidString)")
    }

    // Only osmatesd knows whether the build carries the account client, so no build checks before it answers, a beta
    // before 1.0.0 included.
    @Test(arguments: [nil, "", "beta"])
    func noBuildChecksBeforeOsmatesdAnswers(channel: String?) {
        let updater = updater(channel: channel)
        #expect(updater.coverage == .unread)
        #expect(!updater.mayCheck(inBackground: false))
        #expect(SoftwareUpdater(sparkle: nil, channel: channel).coverage == .unread)
    }

    // A beta with the account client keeps to its account's year of updates, as a release does.
    @Test func aBetaWithAnAccountKeepsToItsYearOfUpdates() {
        let updater = updater(channel: "beta")
        updater.cover(.pro(updatesThrough: Self.end))
        #expect(updater.mayCheck(inBackground: true))
        let offer = updater.offer(
            [Self.later, Self.before], released: \.released, version: { "1.\($0.version).0" },
            isNewer: { $0.version > $1.version })
        #expect(item(offer) == Self.before)
    }

    // A beta without it has no year once osmatesd says so, and Sparkle picks as it does.
    @Test func aBetaWithoutAnAccountHasNoYearOnceOsmatesdSaysSo() {
        let updater = updater(channel: "beta")
        updater.cover(.beta)
        #expect(updater.coverage == .every && updater.mayCheck(inBackground: true))
        let offer = updater.offer(
            [Self.later, Self.before], released: \.released, version: { "1.\($0.version).0" },
            isNewer: { $0.version > $1.version })
        #expect(picksItself(offer))
    }

    func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func sparklesOwnCheckWaitsForTheEditionThenRunsAtOnce() {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start(betaToken: nil)

        #expect(!updater.mayCheck(inBackground: false), "nor does one the person asked for")
        #expect(!updater.mayCheck(inBackground: true))
        #expect(sparkle.resets == 0)

        updater.cover(.pro(updatesThrough: Self.end))
        #expect(updater.coverage == .through(Self.end))
        #expect(sparkle.resets == 1)
        #expect(updater.mayCheck(inBackground: true))
    }

    // The person's check reads the edition first, through the account model, and never lets Sparkle pick past the year.
    @Test func aCheckThePersonAsksForReadsTheEditionFirst() async throws {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start(betaToken: nil)
        let source = FakeEditionSource(.pro(updatesThrough: Self.end))
        let account = AccountModel(source: source, updater: updater)

        updater.checkForUpdates()
        #expect(!sparkle.events.contains(.checked) && source.reads == 0, "Sparkle checks after the read")
        try await until { sparkle.events.contains(.checked) }
        #expect(source.reads == 1 && updater.coverage == .through(Self.end))
        #expect(updater.mayCheck(inBackground: false))
        let offer = updater.offer(
            [Self.later, Self.before], released: \.released, version: { "\($0.version)" },
            isNewer: { $0.version > $1.version })
        #expect(item(offer) == Self.before)
        withExtendedLifetime(account) {}
    }

    @Test func aCheckThePersonAsksForThatTheReadCantTellIsRefused() async throws {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start(betaToken: nil)
        let source = FakeEditionSource()
        source.fail(with: ServiceError.launchFailed("osmatesd"))
        let account = AccountModel(source: source, updater: updater)

        updater.checkForUpdates()
        try await until { sparkle.events.contains(.checked) }
        #expect(source.reads == 1 && updater.coverage == .unread)
        #expect(!updater.mayCheck(inBackground: false), "Sparkle shows the person why")
        #expect(source.reads == 1, "the check read just before")

        source.set(.free(.account, lapse: .unconfirmed(since: Self.end)))
        updater.checkForUpdates()
        try await until { sparkle.events.count { $0 == .checked } == 2 }
        #expect(source.reads == 2 && !updater.mayCheck(inBackground: false), "nor can a lapse that hides its year")
        withExtendedLifetime(account) {}
    }

    @Test func aCheckTellsTheNewestReleaseTheYearLeftOut() {
        let updater = updater()
        updater.cover(.pro(updatesThrough: Self.end))

        #expect(updater.mayCheck(inBackground: true))
        let offer = updater.offer(
            [Self.later, Self.before], released: \.released, version: { "1.\($0.version).0" },
            isNewer: { $0.version > $1.version })
        #expect(item(offer) == Self.before)
        #expect(updater.uncovered == nil, "not before the check ends")
        updater.checkEnded()
        #expect(updater.uncovered == UncoveredRelease(version: "1.15.0", released: Self.later.released))

        #expect(updater.mayCheck(inBackground: true))
        _ = updater.offer(
            [Self.before], released: \.released, version: { "1.\($0.version).0" }, isNewer: { $0.version > $1.version })
        updater.checkEnded()
        #expect(updater.uncovered == nil)
    }

    @Test func installAnywayChecksOnceForTheNewest() {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start(betaToken: nil)
        updater.cover(.pro(updatesThrough: Self.end))

        updater.installAnyway()
        #expect(sparkle.events.last == .checked)
        #expect(updater.mayCheck(inBackground: false))
        let anyway = updater.offer(
            [Self.later], released: \.released, version: { "\($0.version)" }, isNewer: { $0.version > $1.version })
        #expect(picksItself(anyway))
        updater.checkEnded()

        #expect(updater.mayCheck(inBackground: true))
        let next = updater.offer(
            [Self.later], released: \.released, version: { "\($0.version)" }, isNewer: { $0.version > $1.version })
        guard case .nothing = next else {
            Issue.record("the next check offered \(next)")
            return
        }
    }

    // A renewal moves the year: Sparkle checks again, and a lapse that can't tell its year keeps the last one.
    @Test func aNewYearChecksAgainAndAnUnknownOneKeepsTheLast() {
        let sparkle = FakeSparkleUpdater()
        let updater = updater(sparkle)
        updater.start(betaToken: nil)
        updater.cover(.pro(updatesThrough: Self.end))
        let resets = sparkle.resets

        updater.cover(.free(.account, lapse: .unconfirmed(since: Self.end)))
        #expect(updater.coverage == .through(Self.end) && sparkle.resets == resets)

        let renewed = Self.end.addingTimeInterval(365 * Self.day)
        updater.cover(.pro(updatesThrough: renewed))
        #expect(updater.coverage == .through(renewed) && sparkle.resets == resets + 1)

        updater.cover(.pro(updatesThrough: renewed))
        #expect(sparkle.resets == resets + 1)
    }
}
