import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd decides with the beta's rule, then the official app's account, then Free, and reads its source at each
// check as it holds for this build (ADR-0164).
@Suite(.timeLimit(.minutes(1))) struct EditionsTests {
    static let release = EditionBuild(
        version: "1.0.0", channel: "", released: Date(timeIntervalSince1970: 1_790_000_000))
    static let pro = Entitlement(
        edition: .pro, basis: .account, features: Set(EditionFeature.allCases),
        updatesThrough: Date(timeIntervalSince1970: 1_800_000_000),
        validThrough: Date(timeIntervalSince1970: 1_795_000_000))

    @Test func aBuildFromSourceIsFreeWithNoAccount() async throws {
        let source = EditionSources.choose(for: Self.release, official: nil)
        #expect(source is FreeEdition)
        let entitlement = try await source.entitlement()
        #expect(entitlement == .free(.builtFromSource))
        #expect(entitlement.machineLimit == 2)
    }

    @Test func theOfficialAppDecidesWithItsAccountOutsideTheBeta() async throws {
        let official = FakeEditionSource(Self.pro)
        let source = EditionSources.choose(for: Self.release, official: official)
        #expect(try await source.entitlement() == Self.pro)
        #expect(official.reads == 1)
    }

    // The beta is free for everyone and nothing is sold during it, so a build before 1.0.0 asks no account on either
    // channel, the official app's included (ADR-0164 point 5).
    @Test(arguments: [
        EditionBuild(version: "0.4.0", channel: nil, released: nil),
        EditionBuild(version: "0.4.0", channel: "", released: nil),
        EditionBuild(version: "0.4.0", channel: "beta", released: nil),
    ])
    func aBuildBeforeOnePointZeroGivesEveryoneTheBetasEntitlement(build: EditionBuild) async throws {
        let official = FakeEditionSource(.free(.account))
        for source in [
            EditionSources.choose(for: build, official: official), EditionSources.choose(for: build, official: nil),
        ] {
            #expect(source is BetaEdition)
            #expect(try await source.entitlement() == .beta)
        }
        #expect(official.reads == 0)
    }

    // From 1.0.0 a beta of Sparkle's channel follows the editions as a release does: the official app's account, or
    // Free in a build from source (ADR-0164 point 5).
    @Test(arguments: [
        EditionBuild(version: "1.3.0", channel: "beta", released: Date(timeIntervalSince1970: 1_790_000_000)),
        EditionBuild(version: "1.0.0", channel: "beta", released: nil),
    ])
    func aBetaFromOnePointZeroFollowsTheAccountOrFree(build: EditionBuild) async throws {
        let official = FakeEditionSource(Self.pro)
        let account = EditionSources.choose(for: build, official: official)
        #expect(!(account is BetaEdition))
        #expect(try await account.entitlement() == Self.pro)
        #expect(official.reads == 1)

        let fromSource = EditionSources.choose(for: build, official: nil)
        #expect(fromSource is FreeEdition)
        #expect(try await fromSource.entitlement() == .free(.builtFromSource))
    }

    @Test func aReleaseFromOnePointZeroFollowsTheAccountOrFree() async throws {
        for build in [Self.release, EditionBuild(version: "2.1.0", channel: nil, released: nil)] {
            let official = FakeEditionSource(Self.pro)
            #expect(try await EditionSources.choose(for: build, official: official).entitlement() == Self.pro)
            #expect(official.reads == 1)
            #expect(EditionSources.choose(for: build, official: nil) is FreeEdition)
        }
    }

    // A Pro year that ended before this beta came out leaves it Free, as it would a release (ADR-0164 point 10).
    @Test func aBetaFromOnePointZeroPastTheYearRunsFree() async {
        let through = Date(timeIntervalSince1970: 1_789_000_000)
        var pro = Self.pro
        pro.updatesThrough = through
        let build = EditionBuild(
            version: "1.3.0", channel: "beta", released: Date(timeIntervalSince1970: 1_790_000_000))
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
        pro.updatesThrough = through
        let editions = Editions(
            source: FakeEditionSource(pro), build: Self.release, now: { Date(timeIntervalSince1970: 1_794_000_000) })
        #expect(await editions.entitlement() == .free(.account, lapse: .releaseAfterUpdates(updatesThrough: through)))
        let covered = Editions(
            source: FakeEditionSource(pro), build: EditionBuild(version: "1.0.0", channel: "", released: through),
            now: { Date(timeIntervalSince1970: 1_794_000_000) })
        #expect(await covered.entitlement() == pro)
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
