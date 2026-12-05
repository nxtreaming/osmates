import CryptoKit
import Foundation
import Testing

// scripts/release/release.sh writes Homebrew's cask for a release on the default channel only, whose disk image is the
// one in its GitHub release, whatever the release's downloads (ADR-0127 point 9, ADR-0230).
@Suite(.timeLimit(.minutes(1))) struct ReleaseCaskTests {
    func release(channel: String) throws -> (outcome: ReleaseNotesTests.Outcome, cask: String?, image: Data) {
        let folder = try ReleaseNotesTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = Data("not a disk image".utf8)
        try image.write(to: folder.appending(path: "OSMates-9.8.7.dmg"))
        let outcome = try ReleaseNotesTests.release(
            "DMG=\"$OUT/OSMates-9.8.7.dmg\"; CHANNEL=\(channel); write_cask", in: folder,
            environment: ["OSMATES_DOWNLOADS": "https://elsewhere.example.test/"])
        let cask = try? String(contentsOf: folder.appending(path: "osmates.rb"), encoding: .utf8)
        return (outcome, cask, image)
    }

    @Test func writesTheCaskOfADefaultChannelRelease() throws {
        let (outcome, cask, image) = try release(channel: "")

        #expect(outcome.status == 0, "\(outcome.error)")
        let lines = try #require(cask).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.contains(#"version "9.8.7""#))
        let digest = SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
        #expect(lines.contains(#"sha256 "\#(digest)""#))
        #expect(
            lines.contains(
                #"url "https://github.com/osmates/osmates/releases/download/v#{version}/OSMates-#{version}.dmg""#),
            "the disk image of its GitHub release")
        #expect(lines.contains(#"url "https://downloads.osmates.com/appcast.xml""#), "every build's feed")
    }

    @Test func writesNoCaskForABeta() throws {
        let (outcome, cask, _) = try release(channel: "beta")

        #expect(outcome.status == 0, "\(outcome.error)")
        #expect(cask == nil)
    }
}
