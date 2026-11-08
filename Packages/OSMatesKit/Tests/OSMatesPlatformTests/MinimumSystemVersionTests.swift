import Foundation
import Testing

// scripts/release/release.sh checks that the app and its worker need macOS 27, which LaunchServices names on an earlier macOS
// (ADR-0106).
@Suite(.timeLimit(.minutes(1))) struct MinimumSystemVersionTests {
    @Test func acceptsMacOS27InTheAppAndTheWorker() throws {
        let folder = try Self.app(minimum: "27.0", workerMinimum: "27.0")
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("check_minimum_macos \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test func refusesAnEarlierMacOSInTheWorkerAndNamesItsFile() throws {
        let folder = try Self.app(minimum: "27.0", workerMinimum: "26.0")
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("check_minimum_macos \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 1, "\(outcome.error)")
        #expect(
            outcome.error.contains(
                "OSMatesWorker.app/Contents/Info.plist's LSMinimumSystemVersion is '26.0', not '27.0'"),
            "\(outcome.error)")
    }

    @Test func refusesAnAppWithoutTheKey() throws {
        let folder = try Self.app(minimum: nil, workerMinimum: "27.0")
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("check_minimum_macos \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 1, "\(outcome.error)")
        #expect(
            outcome.error.contains("OSMates.app/Contents/Info.plist has no LSMinimumSystemVersion"), "\(outcome.error)")
    }

    // The app's two Info.plist files, which is all check_minimum_macos reads.
    static func app(minimum: String?, workerMinimum: String?) throws -> URL {
        let folder = try ReleaseNotesTests.folder()
        for (path, value) in [
            ("OSMates.app/Contents", minimum),
            ("OSMates.app/Contents/Helpers/OSMatesWorker.app/Contents", workerMinimum),
        ] {
            let contents = folder.appending(path: path)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleShortVersionString": "9.8.7"]
            info["LSMinimumSystemVersion"] = value
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appending(path: "Info.plist"))
        }
        return folder
    }
}
