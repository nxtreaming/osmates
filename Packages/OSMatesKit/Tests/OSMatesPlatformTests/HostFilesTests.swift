import Foundation
import OSMatesApplication
import Testing

@testable import OSMatesPlatform

@Suite(.timeLimit(.minutes(1))) struct HostFilesTests {
    // The temporary folder resolved, as /var is /private/var: HostFiles writes only along paths without a link.
    static func temporaryRoot() throws -> URL {
        guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw POSIXError(.ENOENT)
        }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved)).appending(path: "osmates-host-files-\(UUID().uuidString)")
    }

    // A folder of a file dragged off a guest's window moves to where the person dropped it, and never over another.
    @Test func movesAFolderToWhereNothingIs() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appending(path: ".x.partial/b"), withIntermediateDirectories: true)
        try Data("c".utf8).write(to: root.appending(path: ".x.partial/b/c.txt"))
        try FileManager.default.createDirectory(at: root.appending(path: "taken"), withIntermediateDirectories: true)
        let files = HostFiles()

        try files.move(root.appending(path: ".x.partial/b").path, to: root.appending(path: "b").path)

        #expect(try Data(contentsOf: root.appending(path: "b/c.txt")) == Data("c".utf8))
        #expect(try files.contents(of: root.appending(path: ".x.partial").path).isEmpty)
        #expect(throws: HostFileError.self) {
            try files.move(root.appending(path: "b").path, to: root.appending(path: "taken").path)
        }
    }

    @Test func archivesSeveralItemsUnderAFolder() async throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "a/Ảnh"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "b"), withIntermediateDirectories: true)
        try Data("note".utf8).write(to: root.appending(path: "a/Ghi chú.txt"))
        try Data("photo".utf8).write(to: root.appending(path: "a/Ảnh/1.png"))
        try Data("other".utf8).write(to: root.appending(path: "b/c.txt"))
        let files = HostFiles()

        let archive = try files.archive(
            items: [
                root.appending(path: "a/Ghi chú.txt").path, root.appending(path: "a/Ảnh").path,
                root.appending(path: "b/c.txt").path,
            ], under: "n")
        let unpacked = root.appending(path: "out").path
        let sink = try files.extract(into: unpacked)
        while let data = try await archive.read(upTo: 65536) {
            try await sink.write(data)
        }
        _ = try await archive.finish()
        _ = try await sink.finish()

        #expect(try files.contents(of: unpacked) == ["n"])
        #expect(try files.contents(of: "\(unpacked)/n").sorted() == ["Ghi chú.txt", "c.txt", "Ảnh"].sorted())
        #expect(try Data(contentsOf: URL(filePath: "\(unpacked)/n/Ảnh/1.png")) == Data("photo".utf8))
        #expect(try files.item(at: root.appending(path: "a/Ảnh").path)?.count == 2)
        try files.remove("\(unpacked)/n")
        #expect(try files.contents(of: unpacked).isEmpty)
        #expect(try files.contents(of: "\(unpacked)/missing").isEmpty)
    }

    func unpack(_ archive: any HostByteSource, into folder: String) async throws {
        let sink = try HostFiles().extract(into: folder)
        while let data = try await archive.read(upTo: 65536) {
            try await sink.write(data)
        }
        _ = try await archive.finish()
        _ = try await sink.finish()
    }

    // bsdtar's replacement takes & as itself and ~ as the match, unlike sed's.
    @Test func namesEntriesWithAnyCharacters() async throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "src"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appending(path: "src/a.txt"))
        let files = HostFiles()
        let name = #"R&D ~1 \x"#

        try await unpack(
            try files.archive(root.appending(path: "src").path, as: name), into: root.appending(path: "one").path)
        try await unpack(
            try files.archive(items: [root.appending(path: "src/a.txt").path], under: name),
            into: root.appending(path: "two").path)

        #expect(try files.contents(of: root.appending(path: "one").path) == [name])
        #expect(try files.contents(of: root.appending(path: "two").path) == [name])
    }

    @Test func checksThatItemsAreOnlyFilesAndFolders() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        try manager.createDirectory(at: root.appending(path: "folder/inner"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appending(path: "folder/inner/a.txt"))
        try Data("b".utf8).write(to: root.appending(path: "b.txt"))
        let files = HostFiles()

        try files.checkPlainItems(["folder", "b.txt"], in: root.path)
        #expect(throws: (any Error).self) { try files.checkPlainItems(["missing"], in: root.path) }

        try manager.createSymbolicLink(
            atPath: root.appending(path: "folder/inner/hosts").path, withDestinationPath: "/etc/hosts")
        #expect(throws: (any Error).self) { try files.checkPlainItems(["folder"], in: root.path) }
        try manager.createSymbolicLink(atPath: root.appending(path: "link").path, withDestinationPath: "/etc")
        #expect(throws: (any Error).self) { try files.checkPlainItems(["link"], in: root.path) }

        try manager.linkItem(at: root.appending(path: "b.txt"), to: root.appending(path: "c.txt"))
        #expect(throws: (any Error).self) { try files.checkPlainItems(["c.txt"], in: root.path) }
    }

    // A share's path the guest named reaches its file through folders only, and the Mac gets the names its folders hold
    // (ADR-0043).
    @Test func findsPathsThatFoldersLeadTo() throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        try manager.createDirectory(at: root.appending(path: "share/folder/inner"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appending(path: "outside"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appending(path: "share/folder/a.txt"))
        try Data("b".utf8).write(to: root.appending(path: "outside/b.txt"))
        try manager.createSymbolicLink(
            atPath: root.appending(path: "share/linked").path, withDestinationPath: root.appending(path: "outside").path
        )
        try manager.createSymbolicLink(
            atPath: root.appending(path: "share/folder/last").path,
            withDestinationPath: root.appending(path: "outside/b.txt").path)
        #expect(mkfifo(root.appending(path: "share/fifo").path, 0o644) == 0)
        let files = HostFiles()
        let share = root.appending(path: "share").path

        #expect(files.plainPath(share + "/folder/a.txt", inside: share) == share + "/folder/a.txt")
        #expect(files.plainPath(share + "/folder/inner", inside: share) == share + "/folder/inner")
        #expect(files.plainPath(share, inside: share) == share)
        #expect(
            files.plainPath(share.uppercased() + "/folder/a.txt", inside: share) == share + "/folder/a.txt",
            "the share's folder in any case")
        // Explorer gives the names of a share's folders in capitals.
        let ignoresCase =
            try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false
        #expect(
            files.plainPath(share + "/FOLDER/A.TXT", inside: share) == (ignoresCase ? share + "/folder/a.txt" : nil),
            "the names the folder holds")
        #expect(files.plainPath(share + "/linked/b.txt", inside: share) == nil, "through a link")
        #expect(files.plainPath(share + "/folder/last", inside: share) == nil, "a link at the end")
        #expect(files.plainPath(share + "/fifo", inside: share) == nil)
        #expect(files.plainPath(share + "/folder/missing.txt", inside: share) == nil)
        #expect(files.plainPath(share + "/folder/a.txt/x", inside: share) == nil, "a file on the way")
        #expect(files.plainPath(root.appending(path: "outside/b.txt").path, inside: share) == nil)
        #expect(files.plainPath(share + "/folder/../../outside/b.txt", inside: share) == nil)
    }
}
