import Foundation
import OSMatesDomain
import OSMatesPlatform
import Testing

// Only Xcode as Apple signed it is copied into a machine (ADR-0179).
@Suite(.timeLimit(.minutes(1))) struct SystemHostXcodeTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "host-xcode-\(UUID().uuidString)")

    @Test func noAppThereIsMissing() async throws {
        let path = folder.appending(path: "Xcode.app").path(percentEncoded: false)
        await #expect(throws: MachineRequestProblem.Reason.xcodeMissing(path)) {
            try await SystemHostXcode().xcode(at: path)
        }
    }

    // A bundle that says it is Xcode, with Xcode's version files, and no signature of Apple's.
    @Test func anUnsignedBundleIsNotApples() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appending(path: "Xcode.app", directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "com.apple.dt.Xcode", "CFBundleShortVersionString": "27.1"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        let version: [String: Any] = ["CFBundleShortVersionString": "27.1", "ProductBuildVersion": "27A9275"]
        try PropertyListSerialization.data(fromPropertyList: version, format: .xml, options: 0)
            .write(to: contents.appending(path: "version.plist"))

        let path = app.path(percentEncoded: false)
        await #expect(throws: MachineRequestProblem.Reason.xcodeNotApple(path)) {
            try await SystemHostXcode().xcode(at: path)
        }
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: "/Applications/Xcode.app/Contents/version.plist")))
    func readsTheMacsXcode() async throws {
        let xcode = try await SystemHostXcode().xcode(at: "/Applications/Xcode.app")
        #expect(xcode.path == "/Applications/Xcode.app")
        #expect(!xcode.version.isEmpty && xcode.build.first?.isNumber == true)
    }
}
