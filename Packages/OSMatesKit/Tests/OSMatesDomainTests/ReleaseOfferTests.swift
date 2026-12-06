import Foundation
import OSMatesDomain
import Testing

// ADR-0240: osmatesd reads the items it may offer, and picks through the rule Sparkle's delegate takes.
@Suite struct ReleaseOfferTests {
    static let macOS = MacOSVersion("26.4")!

    func feed() throws -> Data {
        try Data(
            contentsOf: try #require(Bundle.module.url(forResource: "Fixtures/Appcast/appcast", withExtension: "xml")))
    }

    func releases(channels: Set<String> = ["beta"], macOS: MacOSVersion = macOS) throws -> [ReleaseOffer] {
        try #require(ReleaseOffer.appcast(try feed(), channels: channels, macOS: macOS))
    }

    @Test func readsTheItemsOnTheAllowedChannelsThatRunHere() throws {
        #expect(try releases(channels: []).map(\.build) == ["0.3.1"], "the default channel only")
        #expect(try releases().map(\.build) == ["0.4.0", "0.3.1", "0.3.0"], "0.5.0 needs macOS 27")
        #expect(try releases(macOS: MacOSVersion("27.0")!).map(\.build) == ["0.5.0", "0.4.0", "0.3.1", "0.3.0"])

        let beta = try #require(try releases().first)
        #expect(beta.version == "0.4.0" && beta.channel == "beta" && beta.shown == "0.4.0 beta")
        #expect(beta.released == Date(timeIntervalSince1970: 1_797_123_600), "Sun, 13 Dec 2026 08:00:00 +0700")
        let fix = try releases()[1]
        #expect(fix.channel == nil && fix.shown == "0.3.1 beta", "before 1.0.0, as About")
        #expect(ReleaseOffer(version: "1.0.1", build: "1.0.1").shown == "1.0.1")
    }

    @Test func aFeedXMLParserRefusesReadsAsNone() {
        #expect(ReleaseOffer.appcast(Data("<rss><channel><item>".utf8), channels: [], macOS: Self.macOS) == nil)
        #expect(ReleaseOffer.appcast(Data("<rss><channel/></rss>".utf8), channels: [], macOS: Self.macOS) == [])
    }

    @Test func offersTheNewestPastTheRunningBuild() throws {
        let releases = try releases()
        func offer(_ coverage: UpdateCoverage, running: String) -> String? {
            coverage.release(in: releases, running: running, build: \.build, released: \.released)?.build
        }
        #expect(offer(.every, running: "0.3.0") == "0.4.0")
        #expect(offer(.every, running: "0.4.0") == nil)
        #expect(offer(.every, running: "0.10.0") == nil, "0.10.0 is newer than 0.4.0")
        // A Pro year that ended before 0.4.0's day: Sparkle offers 0.3.1, and 0.4.0 only after Install Anyway.
        let year = UpdateWindow(from: Date(timeIntervalSince1970: 0), until: Date(timeIntervalSince1970: 1_797_000_000))
        #expect(offer(.within([year]), running: "0.3.0") == "0.3.1")
        #expect(offer(.within([year]), running: "0.3.1") == nil)
    }

    @Test func comparesBuildsAsSparkleDoes() {
        #expect(UpdateCoverage.isNewer("0.10.0", than: "0.9.0"))
        #expect(UpdateCoverage.isNewer("1.0.0", than: "0.30.2"))
        #expect(!UpdateCoverage.isNewer("0.4.0", than: "0.4.0"))
        #expect(!UpdateCoverage.isNewer("0.3.9", than: "0.4.0"))
    }

    @Test func wordsTheNotice() {
        let notice = Notice(
            id: .update, sequence: 1,
            subject: .updateAvailable(
                ReleaseOffer(
                    version: "0.4.0", build: "0.4.0", channel: "beta")))
        #expect(notice.title == "Update available" && notice.body == "OSMates 0.4.0 beta is available.")
        #expect(notice.thread == "update" && notice.category == "notice" && notice.actions.isEmpty)
        #expect(!notice.makesSound && notice.machine == nil && notice.isWithdrawable)
    }
}
