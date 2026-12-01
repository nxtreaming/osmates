import Foundation
import OSMatesDomain
import Testing

// About and the library's sidebar say beta before 1.0.0 and on Sparkle's beta channel (ADR-0092).
@Suite struct ReleaseStageTests {
    @Test(arguments: ["0.1.0", "0.12.3", "0.0.1"])
    func isABetaBeforeOnePointZero(version: String) {
        #expect(ReleaseStage(version: version, channel: nil) == .beta)
        #expect(ReleaseStage(version: version, channel: "") == .beta)
    }

    @Test func isAReleaseFromOnePointZeroOnTheDefaultChannel() {
        #expect(ReleaseStage(version: "1.0.0", channel: nil) == .release)
        #expect(ReleaseStage(version: "1.0.0", channel: "") == .release)
        #expect(ReleaseStage(version: "2.3.4", channel: nil) == .release)
    }

    @Test func isABetaOnTheBetaChannel() {
        #expect(ReleaseStage(version: "1.1.0", channel: "beta") == .beta)
        #expect(ReleaseStage(version: "0.2.0", channel: "beta") == .beta)
    }

    @Test(arguments: ["", "x", "x.1.0", ".1.0", "-1.0.0"])
    func isABetaForAVersionWithoutAMajorOfOneOrMore(version: String) {
        #expect(ReleaseStage(version: version, channel: nil) == .beta)
        #expect(ReleaseStage.isBeforeOnePointZero(version))
    }

    // The label follows the channel too; the edition reads the version alone (ADR-0164 point 5).
    @Test func theChannelMakesABetaThatIsNotBeforeOnePointZero() {
        #expect(ReleaseStage(version: "1.1.0", channel: "beta") == .beta)
        #expect(!ReleaseStage.isBeforeOnePointZero("1.1.0"))
        #expect(ReleaseStage.isBeforeOnePointZero("0.2.0"))
    }

    @Test func readsTheBundlesVersionAndChannel() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-release-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let release = try Self.bundle(in: folder, named: "Release", version: "1.2.0", channel: "")
        let beta = try Self.bundle(in: folder, named: "Beta", version: "1.2.0", channel: "beta")
        let unmarked = try Self.bundle(in: folder, named: "Unmarked", version: "0.3.0", channel: nil)

        #expect(release.releaseVersion == "1.2.0")
        #expect(release.releaseStage == .release)
        #expect(beta.releaseStage == .beta)
        #expect(unmarked.releaseVersion == "0.3.0")
        #expect(unmarked.releaseStage == .beta)
    }

    @Test func aBundleWithoutAVersionReadsAsZero() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-release-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let bare = try Self.bundle(in: folder, named: "Bare", version: nil, channel: nil)

        #expect(bare.releaseVersion == "0.0.0")
        #expect(bare.releaseStage == .beta)
    }

    private static func bundle(
        in folder: URL, named name: String, version: String?, channel: String?
    ) throws -> Bundle {
        let url = folder.appending(path: "\(name).app", directoryHint: .isDirectory)
        let contents = url.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": "com.osmates.tests.\(name)"]
        info["CFBundleShortVersionString"] = version
        info["OSMatesReleaseChannel"] = channel
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        return try #require(Bundle(url: url))
    }
}
