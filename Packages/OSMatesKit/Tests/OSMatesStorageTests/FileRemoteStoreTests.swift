import Foundation
import OSMatesDomain
import OSMatesStorage
import Testing

// Remote's settings.json and tokens.json, which osmatesd alone writes, 0600 and whole (ADR-0150 point 6).
struct FileRemoteStoreTests {
    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "osmates-remote-\(UUID().uuidString)/Remote")
    }

    @Test func offWithNoTokensUntilSomethingIsSaved() throws {
        let store = FileRemoteStore(folder: Self.folder())
        #expect(try store.loadSettings() == RemoteSettings())
        #expect(try store.loadTokens() == RemoteTokenBook())
    }

    @Test func keepsSettingsAndTokenDigestsOwnerOnly() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let store = FileRemoteStore(folder: folder)
        let secret = RemoteTokenSecret.make()
        let token = RemoteToken(
            name: "ci", profile: .readOnly, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
        try store.saveSettings(RemoteSettings(local: true))
        try store.saveTokens(RemoteTokenBook(tokens: [RemoteTokenRecord(token: token, digest: secret.digest)]))

        let again = FileRemoteStore(folder: folder)
        #expect(try again.loadSettings() == RemoteSettings(local: true))
        #expect(try again.loadTokens().tokens == [RemoteTokenRecord(token: token, digest: secret.digest)])
        let text = try String(contentsOf: folder.appending(path: "tokens.json"), encoding: .utf8)
        #expect(!text.contains(secret.text) && text.contains(secret.digest.hex))
        for name in ["settings.json", "tokens.json"] {
            let mode =
                try FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path)[
                    .posixPermissions] as? Int
            #expect(mode == 0o600, "\(name)")
        }
        let folderMode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        #expect(folderMode == 0o700)
    }

    @Test func refusesAFileItCannotRead() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: folder.appending(path: "tokens.json"))
        #expect(throws: (any Error).self) { try FileRemoteStore(folder: folder).loadTokens() }
    }
}
