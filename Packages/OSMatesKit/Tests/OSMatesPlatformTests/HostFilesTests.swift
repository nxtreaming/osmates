import Foundation
import OSMatesApplication
import Testing

@testable import OSMatesPlatform

@Suite(.timeLimit(.minutes(1))) struct HostFilesTests {
    @Test func archivesSeveralItemsUnderAFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "osmates-host-files-\(UUID().uuidString)")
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
        let root = FileManager.default.temporaryDirectory.appending(path: "osmates-host-files-\(UUID().uuidString)")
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
        let root = FileManager.default.temporaryDirectory.appending(path: "osmates-host-files-\(UUID().uuidString)")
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
}
