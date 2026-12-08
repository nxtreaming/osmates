import Foundation
import Testing

// scripts/release/release.sh checks that the app and its worker need the deployment target, macOS 26.4, which
// LaunchServices names on an earlier macOS (ADR-0106, ADR-0221).
@Suite(.timeLimit(.minutes(1))) struct MinimumSystemVersionTests {
    @Test func acceptsTheFloorInTheAppAndTheWorker() throws {
        let folder = try Self.app(minimum: "26.4", workerMinimum: "26.4")
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("check_minimum_macos \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test func refusesAnotherMacOSInTheWorkerAndNamesItsFile() throws {
        let folder = try Self.app(minimum: "26.4", workerMinimum: "26.3")
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("check_minimum_macos \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 1, "\(outcome.error)")
        #expect(
            outcome.error.contains(
                "OSMatesWorker.app/Contents/Info.plist's LSMinimumSystemVersion is '26.3', not '26.4'"),
            "\(outcome.error)")
    }

    @Test func refusesAnAppWithoutTheKey() throws {
        let folder = try Self.app(minimum: nil, workerMinimum: "26.4")
        defer { try? FileManager.default.removeItem(at: folder) }

        let outcome = try ReleaseNotesTests.release("check_minimum_macos \"$OUT/OSMates.app\"", in: folder)

        #expect(outcome.status == 1, "\(outcome.error)")
        #expect(
            outcome.error.contains("OSMates.app/Contents/Info.plist has no LSMinimumSystemVersion"), "\(outcome.error)")
    }

    // The xcconfig is the one source: both packages, the xcframeworks' builds and the Metal probe name its floor.
    @Test func everyBuildOfTheMacNamesTheDeploymentTarget() throws {
        let root = ReleaseNotesTests.repository
        func text(_ path: String) throws -> String {
            try String(contentsOf: root.appending(path: path), encoding: .utf8)
        }
        let target = try #require(
            try text("Configs/Shared.xcconfig").firstMatch(of: /\nMACOSX_DEPLOYMENT_TARGET = ([0-9.]+)\n/).map {
                String($0.1)
            })
        #expect(target == "26.4")
        for manifest in [
            "Packages/OSMatesCore/Package.swift", "Packages/OSMatesKit/Package.swift",
            "Packages/OSMatesEdition/Package.swift", "scripts/test/metal-probe/Package.swift",
        ] {
            #expect(try text(manifest).contains("platforms: [.macOS(\"\(target)\")]"), "\(manifest)")
        }
        for script in ["scripts/build/build-virgl.sh", "scripts/build/build-libtpms.sh"] {
            #expect(try text(script).contains("\nDEPLOYMENT_TARGET=\(target)\n"), "\(script)")
        }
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
