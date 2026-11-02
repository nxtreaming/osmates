import Darwin
import Foundation
import OSMatesMCP
import Testing

// Images go only into the command's own folder, as new files no link reaches; nothing the model or the guest names
// becomes a path (ADR-0143).
@Suite(.timeLimit(.minutes(1))) struct AgentImageFolderTests {
    let home: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(
            path: "agent-images-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    var folder: URL { AgentImageFolder.folder(home: home) }

    func mode(_ path: String) throws -> mode_t {
        var status = stat()
        #expect(lstat(path, &status) == 0)
        return status.st_mode & 0o777
    }

    @Test func makesAPrivateFolderAndNewPrivateFiles() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let images = AgentImageFolder(home: home, process: 700)

        let first = try images.write(Data("one".utf8), extension: "png")
        let second = try images.write(Data("two".utf8), extension: "jpg")

        #expect(folder.path(percentEncoded: false).hasSuffix("/Library/Caches/com.osmates.OSMates/agent/"))
        #expect(first == images.path + "/700-1.png" && !images.path.hasSuffix("/"))
        #expect(second == images.path + "/700-2.jpg")
        #expect(try mode(folder.path(percentEncoded: false)) == 0o700)
        #expect(try mode(first) == 0o600 && FileManager.default.contents(atPath: first) == Data("one".utf8))
    }

    @Test func neverReplacesAFileThere() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let taken = folder.appending(path: "700-1.png").path(percentEncoded: false)
        #expect(FileManager.default.createFile(atPath: taken, contents: Data("theirs".utf8)))

        let written = try AgentImageFolder(home: home, process: 700).write(Data("ours".utf8), extension: "png")

        #expect(written.hasSuffix("/700-2.png"))
        #expect(FileManager.default.contents(atPath: taken) == Data("theirs".utf8))
    }

    @Test func refusesALinkInItsPlace() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let elsewhere = home.appending(path: "elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)

        let images = AgentImageFolder(home: home, process: 700)
        #expect(throws: AgentImageFolder.Problem.link(images.path)) {
            try images.write(Data("x".utf8), extension: "png")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    @Test func refusesAFolderOfAnotherUser() throws {
        defer { try? FileManager.default.removeItem(at: home) }

        let images = AgentImageFolder(home: home, process: 700, user: getuid() + 1)
        #expect(throws: AgentImageFolder.Problem.notOwned(images.path)) {
            try images.write(Data("x".utf8), extension: "png")
        }
    }

    @Test func makesAnExistingFolderPrivate() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

        _ = try AgentImageFolder(home: home, process: 700).write(Data("x".utf8), extension: "png")

        #expect(try mode(folder.path(percentEncoded: false)) == 0o700)
    }

    // Files a day old go before a write; what is not a plain file stays.
    @Test func removesFilesOverADayOld() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let old = folder.appending(path: "600-1.png").path(percentEncoded: false)
        let recent = folder.appending(path: "600-2.png").path(percentEncoded: false)
        let kept = folder.appending(path: "notes", directoryHint: .isDirectory)
        for path in [old, recent] {
            #expect(FileManager.default.createFile(atPath: path, contents: Data("x".utf8)))
        }
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-25 * 60 * 60)], ofItemAtPath: old)
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-25 * 60 * 60)], ofItemAtPath: kept.path(percentEncoded: false))
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-60 * 60)], ofItemAtPath: recent)

        _ = try AgentImageFolder(home: home, process: 700, now: { now }).write(Data("x".utf8), extension: "png")

        #expect(!FileManager.default.fileExists(atPath: old))
        #expect(FileManager.default.fileExists(atPath: recent))
        #expect(FileManager.default.fileExists(atPath: kept.path(percentEncoded: false)))
    }
}
