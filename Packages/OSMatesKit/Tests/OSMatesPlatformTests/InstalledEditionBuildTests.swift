import Foundation
import OSMatesDomain
import OSMatesPlatform
import Testing

// osmatesd reads the app it runs from: its version says whether it is before 1.0.0, whatever its channel, and its
// release date what Pro covers (ADR-0164 point 5).
@Suite struct InstalledEditionBuildTests {
    @Test func readsTheAppsVersionChannelAndReleaseDate() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-edition-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let release = try Self.app(
            in: folder, named: "Release", version: "1.1.0", channel: "", date: "2026-11-10T08:30:00Z")
        let installed = EditionBuild.installed(at: release, version: "9.9.9")
        #expect(installed.version == "1.1.0" && installed.channel == "" && !installed.isBeforeOnePointZero)
        #expect(installed.released == Date(timeIntervalSince1970: 1_794_299_400))

        let debug = try Self.app(in: folder, named: "Debug", version: "0.1.0", channel: "", date: "")
        let built = EditionBuild.installed(at: debug, version: "0.1.0")
        #expect(built.released == nil && built.isBeforeOnePointZero)

        let beta = try Self.app(
            in: folder, named: "Beta", version: "1.2.0", channel: "beta", date: "2026-11-10T08:30:00Z")
        let installedBeta = EditionBuild.installed(at: beta, version: "9.9.9")
        #expect(installedBeta.channel == "beta" && !installedBeta.isBeforeOnePointZero)

        let missing = EditionBuild.installed(at: folder.appending(path: "Gone.app"), version: "1.2.0")
        #expect(missing == EditionBuild(version: "1.2.0", channel: nil, released: nil))
    }

    private static func app(in folder: URL, named name: String, version: String, channel: String, date: String) throws
        -> URL
    {
        let url = folder.appending(path: "\(name).app", directoryHint: .isDirectory)
        let contents = url.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.osmates.tests.edition.\(name)", "CFBundleShortVersionString": version,
            "OSMatesReleaseChannel": channel, "OSMatesReleaseDate": date,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        return url
    }
}
