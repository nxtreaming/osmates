import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0240: each newer release is told once, also across restarts; checks off read nothing and tell nothing.
@Suite(.timeLimit(.minutes(1))) struct ReleaseCheckTests {
    final class Source: ReleaseCheckSource {
        private struct State {
            var preferences = UpdatePreferences(checks: .on, includesBetaVersions: true)
            var record = ReleaseCheckRecord()
            var appcastReads = 0
        }

        private let state = Locked(State())

        var record: ReleaseCheckRecord { state.value.record }
        var appcastReads: Int { state.value.appcastReads }

        func set(_ checks: UpdateStatus.Checks) {
            state.withLock { $0.preferences.checks = checks }
        }

        func skip(_ build: String?) {
            state.withLock { $0.preferences.skipped = build }
        }

        func preferences() -> UpdatePreferences { state.value.preferences }

        func appcast() async throws -> Data {
            state.withLock { $0.appcastReads += 1 }
            return Data(Self.feed.utf8)
        }

        func load() -> ReleaseCheckRecord { state.value.record }

        func save(_ record: ReleaseCheckRecord) {
            state.withLock { $0.record = record }
        }

        static let feed = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel>
            <item><sparkle:channel>beta</sparkle:channel><sparkle:version>0.4.0</sparkle:version>
            <sparkle:shortVersionString>0.4.0</sparkle:shortVersionString></item>
            <item><sparkle:channel>beta</sparkle:channel><sparkle:version>0.3.0</sparkle:version></item>
            </channel></rss>
            """
    }

    static let offer = ReleaseOffer(version: "0.4.0", build: "0.4.0", channel: "beta")
    let source = Source()

    func makeCheck(running: String = "0.3.0") -> ReleaseCheck {
        ReleaseCheck(
            source: source, editions: FakeEditionSource(.beta), running: running, macOS: MacOSVersion("26.4")!)
    }

    func makeNotices(_ check: ReleaseCheck, _ presenter: FakeNoticePresenter) -> Notices {
        Notices(source: FakeNoticeSource(), presenter: presenter, toldUpdate: check.told)
    }

    func held(_ notices: Notices) async throws -> Notice? {
        try await notices.notices(after: nil, waiting: .zero, delivering: true).notices.first { $0.id == .update }
    }

    @Test func aReleaseIsToldOnceAcrossRestarts() async throws {
        let first = makeCheck()
        let presenter = FakeNoticePresenter()
        let notices = makeNotices(first, presenter)
        let running = Task { await first.run(telling: notices) }
        // A poll would say an app follows, which no open is for.
        try await eventually(timeout: .seconds(10)) { source.record.told == "0.4.0" }
        running.cancel()
        try await eventually("osmatesd opens the app hidden to post it", timeout: .seconds(10)) {
            presenter.openings.count == 1
        }
        let told = try #require(try await held(notices))
        #expect(told.subject == .updateAvailable(Self.offer) && !told.isHandled)
        #expect(source.record.checked != nil)
        #expect(
            await first.status() == UpdateStatus(available: Self.offer, checked: source.record.checked, checks: .on))

        let restarted = makeCheck()
        #expect(restarted.told == Self.offer)
        let again = FakeNoticePresenter()
        let next = makeNotices(restarted, again)
        let rerun = Task { await restarted.run(telling: next) }
        try await Task.sleep(for: .milliseconds(200))
        rerun.cancel()
        #expect(again.openings.isEmpty && source.appcastReads == 1, "a day hasn't passed")
        let kept = try #require(try await held(next))
        #expect(
            kept.isHandled && kept.sequence == 1, "delivered from the first page, neither posted again nor withdrawn")

        let updated = makeCheck(running: "0.4.0")
        #expect(updated.told == nil)
        #expect(await updated.status().available == nil, "installed since")
    }

    @Test(arguments: [UpdateStatus.Checks.off, .managedOff])
    func checksOffReadNothingAndTellNothing(checks: UpdateStatus.Checks) async throws {
        source.save(ReleaseCheckRecord(offer: Self.offer, checked: .distantPast, told: "0.4.0"))
        source.set(checks)
        let check = makeCheck()
        let notices = makeNotices(check, FakeNoticePresenter())
        #expect(try await held(notices)?.isWithdrawn == false)

        let running = Task { await check.run(telling: notices) }
        try await eventually(timeout: .seconds(10)) { try await held(notices)?.isWithdrawn == true }
        running.cancel()
        #expect(source.appcastReads == 0 && source.record.offer == nil)
        #expect(await check.status() == UpdateStatus(available: nil, checked: .distantPast, checks: checks))
    }

    // The rule osmatesd tells by and the app's Update item shows by.
    @Test func aReleaseShowsOnlyWhileSparkleWouldOfferIt() {
        let release = ReleaseOffer(version: "1.0.0", build: "1.0.0")
        #expect(UpdatePreferences(checks: .on, includesBetaVersions: true).shows(Self.offer))
        #expect(!UpdatePreferences(checks: .off, includesBetaVersions: true).shows(Self.offer))
        #expect(!UpdatePreferences(checks: .managedOff, includesBetaVersions: true).shows(Self.offer))
        #expect(!UpdatePreferences(checks: .on, includesBetaVersions: false).shows(Self.offer))
        #expect(UpdatePreferences(checks: .on, includesBetaVersions: false).shows(release))
        #expect(!UpdatePreferences(checks: .on, includesBetaVersions: true, skipped: "0.4.0").shows(Self.offer))
        #expect(UpdatePreferences(checks: .on, includesBetaVersions: true, skipped: "0.3.0").shows(Self.offer))
    }

    // As Sparkle's own checks: nothing up to the version the person skipped, and a newer one again.
    @Test func aSkippedVersionIsNeverTold() async throws {
        source.skip("0.4.0")
        let check = makeCheck()
        let presenter = FakeNoticePresenter()
        let notices = makeNotices(check, presenter)
        let running = Task { await check.run(telling: notices) }
        try await eventually(timeout: .seconds(10)) { source.record.checked != nil }
        try await Task.sleep(for: .milliseconds(200))
        running.cancel()
        #expect(source.record.offer == Self.offer && source.record.told == nil)
        #expect(try await held(notices) == nil && presenter.openings.isEmpty)
        #expect(await check.status().available == nil)

        source.skip("0.3.0")
        #expect(await check.status().available == Self.offer)
    }
}
