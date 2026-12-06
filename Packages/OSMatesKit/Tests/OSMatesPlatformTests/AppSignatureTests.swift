import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// ADR-0093 points 1 and 2: a build is the app's signature, read at its path; a process is replaced once the app there is
// another or its own code is no longer under that path, as after Sparkle's swap and deletion, or a drag.
@Suite(.serialized, .timeLimit(.minutes(2))) struct AppSignatureTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "osmates-app-signature-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    // An ad hoc signed copy of sleep with a sealed resource, and the probe where osmatesd is.
    func app(_ name: String, resource: String) throws -> URL {
        let app = folder.appending(path: "\(name)/OSMates.app", directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents")
        for subfolder in ["MacOS", "Resources", "Helpers"] {
            try FileManager.default.createDirectory(
                at: contents.appending(path: subfolder), withIntermediateDirectories: true)
        }
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.osmates.tests.app-signature", "CFBundleExecutable": "sleeper",
            "CFBundleShortVersionString": "0.2.0", "CFBundlePackageType": "APPL",
            AppSignature.engineRevisionKey: "e1",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: contents.appending(path: "MacOS/sleeper"))
        try FileManager.default.copyItem(at: Probe.executable, to: contents.appending(path: "Helpers/probe"))
        if let library = Probe.library {
            try FileManager.default.copyItem(
                at: library, to: contents.appending(path: "Helpers/\(library.lastPathComponent)"))
        }
        try Data(resource.utf8).write(to: contents.appending(path: "Resources/resource.txt"))
        try tool("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", app.path])
        return app
    }

    // A copy whose signature is the original's, as a drag of the same build makes.
    func copy(_ app: URL, as name: String) throws -> URL {
        let copy = folder.appending(path: "\(name)/OSMates.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try tool("/usr/bin/ditto", [app.path, copy.path])
        try #require(AppSignature.build(ofApp: copy) == AppSignature.build(ofApp: app))
        return copy
    }

    func tool(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(path) \(arguments.joined(separator: " "))")
    }

    @Test func readsTheBuildOfASystemApp() throws {
        let build = try #require(AppSignature.build(ofApp: URL(filePath: "/System/Applications/Calculator.app")))

        #expect(!build.version.isEmpty && !build.isUnsigned)
        #expect(build.signature.count >= 40 && build.signature.allSatisfy(\.isHexDigit))
    }

    @Test func aChangedResourceGivesAnotherSignature() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try #require(AppSignature.build(ofApp: try app("a", resource: "one")))
        let second = try #require(AppSignature.build(ofApp: try app("b", resource: "two")))

        #expect(first != second)
        #expect(first.version == "0.2.0" && first.engine == "e1" && !first.isUnsigned)
    }

    // An app that claims osmates.com's links gives clients the https link of a question (ADR-0077 point 8).
    @Test func readsTheAssociatedDomainsTheSignatureClaims() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let plain = try app("a", resource: "one")
        let claiming = try app("b", resource: "one")
        let entitlements = folder.appending(path: "claims.entitlements")
        let claims = ["webcredentials:account.tablepro.app", "applinks:osmates.com"]
        try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.developer.associated-domains": claims], format: .xml, options: 0
        ).write(to: entitlements)
        try tool("/usr/bin/codesign", ["--force", "--sign", "-", "--entitlements", entitlements.path, claiming.path])

        #expect(AppSignature.associatedDomains(ofApp: plain).isEmpty)
        #expect(AppSignature.associatedDomains(ofApp: claiming) == claims)
        #expect(AppSignature.associatedDomains(ofApp: folder.appending(path: "none/OSMates.app")).isEmpty)
    }

    // Sparkle's swap: renamex_np with RENAME_SWAP, then its cleanup deletes the earlier bundle.
    @Test func aSwappedBundleIsReplaced() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let installed = try app("a", resource: "one")
        let next = try app("b", resource: "two")
        let probe = try Probe(in: installed)
        defer { probe.end() }
        #expect(try probe.started() == "build")
        #expect(try probe.ask() == "current")

        try #require(renamex_np(next.path, installed.path, UInt32(RENAME_SWAP)) == 0)
        #expect(try probe.ask() == "replaced")
        try FileManager.default.removeItem(at: next)
        #expect(try probe.ask() == "replaced")
    }

    // The same build swapped in: only the process's own code, now in the moved bundle and then deleted, tells.
    @Test func aSwapWithTheSameBuildIsReplaced() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let installed = try app("a", resource: "one")
        let same = try copy(installed, as: "b")
        let probe = try Probe(in: installed)
        defer { probe.end() }
        #expect(try probe.started() == "build")

        try #require(renamex_np(same.path, installed.path, UInt32(RENAME_SWAP)) == 0)
        #expect(try probe.ask() == "replaced", "its code is in the moved bundle")
        try FileManager.default.removeItem(at: same)
        #expect(try probe.ask() == "replaced", "its code was deleted")
    }

    // A drag in Finder removes the bundle and copies the new one.
    @Test func aRemovedAndCopiedBundleIsReplaced() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let installed = try app("a", resource: "one")
        let next = try app("b", resource: "two")
        let probe = try Probe(in: installed)
        defer { probe.end() }
        #expect(try probe.started() == "build")

        try FileManager.default.removeItem(at: installed)
        try tool("/usr/bin/ditto", [next.path, installed.path])

        #expect(try probe.ask() == "replaced")
    }

    // This process's code is not in that app, as for one whose bundle moved before it read its build.
    @Test func aBuildReadAcrossASwapIsReplaced() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let installed = try app("a", resource: "one")

        #expect(AppSignature.ownBuild(launchedFrom: installed) == .replaced)
        let signature = AppSignature(launchPath: installed)
        #expect(signature.own == .replaced)
    }

    // A mounted disk image, as a downloaded release is (ADR-0083), which says to move it at launch (ADR-0213).
    @Test func anAppOnADiskImageIsOnAReadOnlyVolume() async throws {
        try await LaunchAgentRegistrationTests.DiskImage.withMounted { app in
            let signature = AppSignature(launchPath: app)
            #expect(signature.isOnReadOnlyVolume)
            #expect(signature.location.mustMove)
        }
        let writable = AppSignature(launchPath: FileManager.default.temporaryDirectory)
        #expect(!writable.isOnReadOnlyVolume)
        #expect(!writable.location.mustMove)
    }

    @Test func findsTheAppThreeFoldersAboveItsHelpers() {
        let app = URL(filePath: "/Applications/OSMates.app")
        #expect(
            AppSignature.launchPath(executable: app.appending(path: "Contents/Helpers/osmatesd")).path == app.path)
        #expect(
            AppSignature.launchPath(workerBundle: app.appending(path: "Contents/Helpers/OSMatesWorker.app")).path
                == app.path)
    }
}

// OSMatesSignatureProbe run from an app's Contents/Helpers, as osmatesd runs, which says whether it is replaced.
final class Probe {
    static var executable: URL {
        Bundle(for: Probe.self).bundleURL.deletingLastPathComponent().appending(path: "OSMatesSignatureProbe")
    }

    // The shared modules' library that swift test builds beside the probe, which loads it through @loader_path. A Debug
    // build in Xcode has none there: the probe finds the framework in PackageFrameworks by Xcode's absolute rpath
    // (ADR-0220).
    static var library: URL? {
        let library = executable.deletingLastPathComponent().appending(path: "libOSMatesCore.dylib")
        return FileManager.default.fileExists(atPath: library.path) ? library : nil
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()

    init(in app: URL) throws {
        process.executableURL = app.appending(path: "Contents/Helpers/probe")
        process.standardInput = input
        process.standardOutput = output
        try process.run()
    }

    func started() throws -> String {
        try line()
    }

    func ask() throws -> String {
        try input.fileHandleForWriting.write(contentsOf: Data("?\n".utf8))
        return try line()
    }

    func end() {
        try? input.fileHandleForWriting.close()
        process.terminate()
    }

    struct Silent: Error {}

    // Within 10 seconds: the suite's time limit cannot end a read that blocks.
    private func line() throws -> String {
        let descriptor = output.fileHandleForReading.fileDescriptor
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                defer { buffer = Data(buffer[buffer.index(after: newline)...]) }
                return String(decoding: buffer[..<newline], as: UTF8.self)
            }
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard ContinuousClock.now < deadline, poll(&ready, 1, 100) >= 0 else { throw Silent() }
            guard ready.revents != 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 256)
            let count = read(descriptor, &chunk, chunk.count)
            guard count > 0 else { throw Silent() }
            buffer.append(contentsOf: chunk.prefix(count))
        }
    }
}
