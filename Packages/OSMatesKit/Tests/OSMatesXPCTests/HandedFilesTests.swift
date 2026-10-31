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
