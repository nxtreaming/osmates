import Foundation
import OSMatesXPC
import Testing
import UniformTypeIdentifiers

// A file dropped or opened through a Finder alias or a symlink is the file it names, told by that file's type, as the
// open panel takes it (ADR-0122).
@Suite struct HandedFilesTests {
    let folder: URL
    let iso: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "osmates-resolved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        iso = folder.appending(path: "real.iso")
        try Data("ISO".utf8).write(to: iso)
    }

    func type(of url: URL) throws -> UTType? {
        try url.resourceValues(forKeys: [.contentTypeKey]).contentType
    }

    @Test func followsAnAliasAndASymlinkToTheFile() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let alias = folder.appending(path: "alias.iso")
        try URL.writeBookmarkData(try iso.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        let link = folder.appending(path: "link.iso")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: iso)
        let real = iso.resolvingSymlinksInPath()
        let isoImage = try #require(UTType("public.iso-image"))

        #expect(try type(of: alias)?.conforms(to: isoImage) == false, "Finder's alias file, not an ISO image")
        for url in [iso, alias, link] {
            let resolved = HandedFiles.resolved(url)
            #expect(resolved.path == real.path, "\(url.lastPathComponent)")
            #expect(try type(of: resolved)?.conforms(to: isoImage) == true, "\(url.lastPathComponent)")
        }
    }

    @Test func keepsAnAliasWhoseFileIsGone() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let alias = folder.appending(path: "alias.iso")
        try URL.writeBookmarkData(try iso.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        try FileManager.default.removeItem(at: iso)

        #expect(HandedFiles.resolved(alias).lastPathComponent == "alias.iso")
    }
}

// The file a disk is exported into, as `osmates vm export` and Export Disk… open it: never truncated by the client, new
// unless replacing, and no link followed (ADR-0147 point 8).
@Suite struct ExportFileTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "osmates-export-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    @Test func makesANewFileItSaysItMade() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "dev.qcow2")
        let opened = try HandedFiles.create(url, replacing: false)
        defer { try? opened.file.handle.close() }
        #expect(opened.created && opened.file.name == "dev.qcow2")
        try opened.file.handle.write(contentsOf: Data("disk".utf8))
        #expect(try Data(contentsOf: url) == Data("disk".utf8))
    }

    @Test func refusesAnExistingFileWithoutReplace() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "dev.img")
        try Data("theirs".utf8).write(to: url)
        #expect(throws: POSIXError(.EEXIST)) { _ = try HandedFiles.create(url, replacing: false) }
        #expect(try Data(contentsOf: url) == Data("theirs".utf8))
    }

    // osmatesd empties a file only once it checked it, so the client never truncates one it replaces.
    @Test func opensWithoutTruncating() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "dev.img")
        try Data("theirs".utf8).write(to: url)
        let opened = try HandedFiles.create(url, replacing: true)
        try opened.file.handle.close()
        #expect(!opened.created)
        #expect(try Data(contentsOf: url) == Data("theirs".utf8))
    }

    @Test func followsNoLink() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "target.img")
        try Data("theirs".utf8).write(to: target)
        let link = folder.appending(path: "link.img")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: POSIXError.self) { _ = try HandedFiles.create(link, replacing: true) }
        #expect(throws: POSIXError(.EEXIST)) { _ = try HandedFiles.create(link, replacing: false) }
    }
}
