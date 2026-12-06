import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import Testing

// ADR-0240: osmatesd reads Sparkle's keys as the app does, the person's over the Info.plist's, and keeps its record.
@Suite struct AppReleaseCheckSourceTests {
    let domain = "com.osmates.OSMates.Tests.\(UUID().uuidString)"

    func app(channel: String) throws -> URL {
        let app = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)/OSMates.app")
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": domain, "SUEnableAutomaticChecks": true, "OSMatesReleaseChannel": channel,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        return app
    }

    @Test func readsThePersonsChoiceOverTheInfoPlist() throws {
        let app = try app(channel: "beta")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let source = AppReleaseCheckSource(app: app, feed: app, domain: domain, suite: domain)

        #expect(source.preferences() == UpdatePreferences(checks: .on, includesBetaVersions: true))
        defaults.set(false, forKey: "SUEnableAutomaticChecks")
        defaults.set(false, forKey: UpdateChannels.includesBetaVersionsKey)
        defaults.set("0.4.0", forKey: UpdatePreferences.skippedVersionKey)
        #expect(source.preferences() == UpdatePreferences(checks: .off, includesBetaVersions: false, skipped: "0.4.0"))
    }

    @Test func keepsItsRecordAndReadsAFileFeed() async throws {
        let app = try app(channel: "")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let feed = app.deletingLastPathComponent().appending(path: "appcast.xml")
        try Data("<rss/>".utf8).write(to: feed)
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let source = AppReleaseCheckSource(app: app, feed: feed, domain: domain, suite: domain)
        #expect(source.load() == ReleaseCheckRecord())
        #expect(!source.preferences().includesBetaVersions)

        let record = ReleaseCheckRecord(
            offer: ReleaseOffer(version: "0.4.0", build: "0.4.0", channel: "beta"),
            checked: Date(timeIntervalSince1970: 1_800_000_000), told: "0.4.0")
        source.save(record)

        #expect(AppReleaseCheckSource(app: app, feed: feed, domain: domain, suite: domain).load() == record)
        #expect(try await source.appcast() == Data("<rss/>".utf8))
    }
}
