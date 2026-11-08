import Foundation
import Testing

// scripts/release/release.sh checks that the app and its worker carry the release's channel, which makes a build a beta
// (ADR-0092).
@Suite(.timeLimit(.minutes(1))) struct ReleaseChannelTests {
    @Test func acceptsABetaWhoseBundlesSayBeta() throws {
        let folder = try Self.app(channel: "beta", workerChannel: "beta")
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("CHANNEL=beta; check_channel \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test func acceptsTheDefaultChannelsEmptyValue() throws {
        let folder = try Self.app(channel: "", workerChannel: "")
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("CHANNEL=; check_channel \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test func refusesAWorkerWithoutTheKey() throws {
        let folder = try Self.app(channel: "", workerChannel: nil)
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("CHANNEL=; check_channel \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 1, "\(outcome.error)")
        #expect(
            outcome.error.contains("OSMatesWorker.app/Contents/Info.plist has no OSMatesReleaseChannel"),
            "\(outcome.error)")
    }

    @Test func refusesAnotherChannel() throws {
        let folder = try Self.app(channel: "beta", workerChannel: "beta")
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("CHANNEL=; check_channel \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 1, "\(outcome.error)")
        #expect(outcome.error.contains("OSMatesReleaseChannel is 'beta', not ''"), "\(outcome.error)")
    }

    // A release folder with the app's two Info.plist files, which is all check_channel reads.
    static func app(channel: String?, workerChannel: String?) throws -> URL {
        let folder = try ReleaseNotesTests.folder()
        for (path, value) in [
            ("OSMates.app/Contents", channel),
            ("OSMates.app/Contents/Helpers/OSMatesWorker.app/Contents", workerChannel),
        ] {
            let contents = folder.appending(path: path)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleShortVersionString": "9.8.7"]
            info["OSMatesReleaseChannel"] = value
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appending(path: "Info.plist"))
        }
        return folder
    }
}
