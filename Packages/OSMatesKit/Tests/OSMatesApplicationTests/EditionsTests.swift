import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd decides with the official app's account wherever the build carries its client, else everything before
// 1.0.0 and Free from it, and reads its source at each check as it holds for this build (ADR-0164).
@Suite(.timeLimit(.minutes(1))) struct EditionsTests {
    static let release = EditionBuild(
        version: "1.0.0", channel: "", released: Date(timeIntervalSince1970: 1_790_000_000))
    static let pro = Entitlement(
        edition: .pro, basis: .account, features: Set(EditionFeature.allCases),
        updateWindows: [year(through: Date(timeIntervalSince1970: 1_800_000_000))],
        validThrough: Date(timeIntervalSince1970: 1_795_000_000))

    static func year(through end: Date) -> UpdateWindow {
        UpdateWindow(from: end.addingTimeInterval(-365 * 86_400), until: end)
    }

    // Each version on each channel: nil and "" are the default channel, as a Debug build and a release write it.
    static func builds(_ versions: [String]) -> [EditionBuild] {
        versions.flatMap { version in
            [nil, "", "beta"].map { EditionBuild(version: version, channel: $0, released: nil) }
        }
    }
    static let beforeOnePointZero = builds(["0.4.0", "0.9.9"])
    static let fromOnePointZero = builds(["1.0.0", "1.3.0"])

    @Test func aBuildFromSourceIsFreeWithNoAccount() async throws {
        let source = EditionSources.choose(for: Self.release, official: nil)
        #expect(source is FreeEdition)
        let entitlement = try await source.entitlement()
        #expect(entitlement == .free(.builtFromSource))
        #expect(entitlement.machineLimit == 2)
    }

    // Selling starts with the account service, during the beta too: a build with the account client follows the
    // account before 1.0.0 and on the beta channel, as a release does.
    @Test(arguments: beforeOnePointZero + fromOnePointZero)
    func theOfficialAppDecidesWithItsAccountOnEveryVersionAndChannel(build: EditionBuild) async throws {
        let official = FakeEditionSource(.free(.account))
        let source = EditionSources.choose(for: build, official: official)
        #expect(!(source is BetaEdition) && !(source is FreeEdition))
        #expect(try await source.entitlement() == .free(.account))
        #expect(official.reads == 1)
    }

    // Without the account client, a build before 1.0.0 runs everything on every channel, with no account.
    @Test(arguments: beforeOnePointZero)
    func aBuildWithoutTheAccountClientRunsEverythingBeforeOnePointZero(build: EditionBuild) async throws {
        let source = EditionSources.choose(for: build, official: nil)
        #expect(source is BetaEdition)
        #expect(try await source.entitlement() == .beta)
    }

    // From 1.0.0, a build without the account client runs Free on every channel, a beta's included.
    @Test(arguments: fromOnePointZero)
    func aBuildWithoutTheAccountClientRunsFreeFromOnePointZero(build: EditionBuild) async throws {
        let source = EditionSources.choose(for: build, official: nil)
        #expect(source is FreeEdition)
        #expect(try await source.entitlement() == .free(.builtFromSource))
    }

    // A Pro year that ended before this beta came out leaves it Free, as it would a release (ADR-0164 point 10).
    @Test(arguments: ["0.4.0", "1.3.0"])
    func aBetaPastTheYearRunsFree(version: String) async {
        let through = Date(timeIntervalSince1970: 1_789_000_000)
        var pro = Self.pro
        pro.updateWindows = [Self.year(through: through)]
        let build = EditionBuild(
            version: version, channel: "beta", released: Date(timeIntervalSince1970: 1_790_000_000))
        let editions = Editions(
            source: EditionSources.choose(for: build, official: FakeEditionSource(pro)), build: build,
            now: { Date(timeIntervalSince1970: 1_794_000_000) })
        #expect(await editions.entitlement() == .free(.account, lapse: .releaseAfterUpdates(updatesThrough: through)))
    }

    // Read at each check, so a lapse needs no timer and a renewal shows at the next one.
    @Test func readsTheSourceAtEachCheckAsItHoldsNow() async {
        let source = FakeEditionSource(Self.pro)
        let clock = Locked(Date(timeIntervalSince1970: 1_794_000_000))
        let editions = Editions(source: source, build: Self.release, now: { clock.value })
        #expect(await editions.entitlement() == Self.pro)
        clock.withLock { $0 = Date(timeIntervalSince1970: 1_795_000_001) }
        let lapsed = await editions.entitlement()
        #expect(lapsed == .free(.account, lapse: .unconfirmed(since: Date(timeIntervalSince1970: 1_795_000_000))))
        var renewed = Self.pro
        renewed.validThrough = Date(timeIntervalSince1970: 1_796_500_000)
        source.set(renewed)
        #expect(await editions.entitlement() == renewed)
        #expect(source.reads == 3)
    }

    // Pro stays on the releases of its year; this build, released after it, runs Free (ADR-0164 point 10).
    @Test func aReleaseAfterTheYearOfUpdatesRunsFree() async {
        let through = Date(timeIntervalSince1970: 1_789_000_000)
        var pro = Self.pro
        pro.updateWindows = [Self.year(through: through)]
        let editions = Editions(
            source: FakeEditionSource(pro), build: Self.release, now: { Date(timeIntervalSince1970: 1_794_000_000) })
        #expect(await editions.entitlement() == .free(.account, lapse: .releaseAfterUpdates(updatesThrough: through)))
        let covered = Editions(
            source: FakeEditionSource(pro), build: EditionBuild(version: "1.0.0", channel: "", released: through),
            now: { Date(timeIntervalSince1970: 1_794_000_000) })
        #expect(await covered.entitlement() == pro)
    }

    // A renewal paid after the year ended: this build, dated in between, runs Free with why (decided 2026-11-28).
    @Test func aReleaseDatedBetweenAYearAndALateRenewalRunsFree() async {
        let ended = Date(timeIntervalSince1970: 1_789_000_000)
        let renewed = Date(timeIntervalSince1970: 1_791_000_000)
        var pro = Self.pro
        pro.updateWindows = [Self.year(through: ended), UpdateWindow(from: renewed, until: renewed + 365 * 86_400)]
        let editions = Editions(
            source: FakeEditionSource(pro), build: Self.release, now: { Date(timeIntervalSince1970: 1_794_000_000) })
        #expect(
            await editions.entitlement()
                == .free(.account, lapse: .releaseBetweenUpdates(ended: ended, renewed: renewed)))
        let later = Editions(
            source: FakeEditionSource(pro), build: EditionBuild(version: "1.0.1", channel: "", released: renewed),
            now: { Date(timeIntervalSince1970: 1_794_000_000) })
        #expect(await later.entitlement() == pro)
    }

    // A source that fails leaves the Mac Free and says why in osmatesd's log.
    @Test func aSourceThatFailsLeavesTheMacFree() async {
        struct Unreadable: Error {}
        let source = FakeEditionSource(Self.pro)
        source.fail(with: Unreadable())
        let logged = Locked<[String]>([])
        let editions = Editions(
            source: source, build: Self.release, now: { Date(timeIntervalSince1970: 1_794_000_000) },
            log: { line in logged.withLock { $0.append(line) } })
        #expect(await editions.entitlement() == .free(.account, lapse: .unreadable))
        #expect(logged.value.count == 1)
        source.set(Self.pro)
        #expect(await editions.entitlement() == Self.pro)
    }
}
