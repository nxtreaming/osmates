import Foundation
import OSMatesApplication
import Testing

@testable import OSMatesPlatform

// A copy's place on the Mac is decided by what exists, resolved, so that a link cannot lead it outside an allowed folder
// (ADR-0077 point 6).
@Suite(.timeLimit(.minutes(1))) struct HostPathTests {
    let root: URL
    let files = HostFiles()

    init() throws {
        let made = FileManager.default.temporaryDirectory.appending(path: "osmates-host-paths-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made.appending(path: "allowed"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: made.appending(path: "outside"), withIntermediateDirectories: true)
        // The temporary folder is under /var, which is /private/var resolved.
        root = URL(filePath: try #require(realpath(made.path, nil).map { String(cString: $0) }))
    }

    var allowed: String { root.appending(path: "allowed").path }

    @Test func aNewFileInsideIsInside() throws {
        let path = try files.resolve(allowed + "/new.txt")
        #expect(path.existing == allowed && path.missing == ["new.txt"])
        #expect(files.contains(allowed, path.existing))
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aNewNestedPathIsInside() throws {
        let path = try files.resolve(allowed + "/a/b/new.txt")
        #expect(path.existing == allowed && path.missing == ["a", "b", "new.txt"])
        #expect(path.path == allowed + "/a/b/new.txt")
        try? FileManager.default.removeItem(at: root)
    }

    @Test func dotDotIsRefused() throws {
        #expect(throws: HostFileError.self) { try files.resolve(allowed + "/missing/../../outside/x") }
        #expect(throws: HostFileError.self) { try files.resolve(allowed + "/missing/./x") }
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aLinkOutIsOutside() throws {
        try FileManager.default.createSymbolicLink(
            atPath: allowed + "/link", withDestinationPath: root.appending(path: "outside").path)
        let path = try files.resolve(allowed + "/link/new.txt")
        #expect(path.existing == root.appending(path: "outside").path)
        #expect(!files.contains(allowed, path.existing))
        try? FileManager.default.removeItem(at: root)
    }

    @Test func createFileMakesMissingFolders() async throws {
        let sink = try files.createFile(allowed + "/a/b/new.txt")
        try await sink.write(Data("hi".utf8))
        _ = try await sink.finish()
        #expect(try Data(contentsOf: URL(filePath: allowed + "/a/b/new.txt")) == Data("hi".utf8))
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aLinkInPlaceOfAMissingFolderIsRefused() throws {
        try FileManager.default.createSymbolicLink(
            atPath: allowed + "/dangling", withDestinationPath: root.appending(path: "nowhere").path)
        #expect(throws: HostFileError.self) { try files.createFile(allowed + "/dangling/new.txt") }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "nowhere").path))
        try? FileManager.default.removeItem(at: root)
    }

    // A guest may put a link in place of a shared folder's subfolder after the copy was allowed: the write refuses it.
    @Test func aFolderSwappedForALinkIsRefused() async throws {
        let outside = root.appending(path: "outside").path
        try FileManager.default.createSymbolicLink(atPath: allowed + "/sub", withDestinationPath: outside)

        #expect(throws: HostFileError.self) { try files.createFile(allowed + "/sub/new.txt") }
        #expect(throws: HostFileError.self) { try files.extractFromGuest(into: allowed + "/sub/unpacked", .tree) }
        #expect(throws: HostFileError.self) { try files.createFile(allowed + "/sub/deeper/new.txt") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty)
        try Data("secret".utf8).write(to: URL(filePath: outside + "/secret.txt"))
        #expect(throws: HostFileError.self) { try files.openFile(allowed + "/sub/secret.txt") }
        #expect(throws: HostFileError.self) { try files.archive(allowed + "/sub/secret.txt", as: "x") }
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aFileTakesItsPlaceOnlyOnceComplete() async throws {
        let sink = try files.createFile(allowed + "/done.txt")
        try await sink.write(Data("part".utf8))
        #expect(!FileManager.default.fileExists(atPath: allowed + "/done.txt"))
        _ = try await sink.finish()
        #expect(try FileManager.default.contentsOfDirectory(atPath: allowed) == ["done.txt"])

        let cancelled = try files.createFile(allowed + "/gone.txt")
        await cancelled.cancel()
        #expect(try FileManager.default.contentsOfDirectory(atPath: allowed) == ["done.txt"])
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aHandedFileIsFoundByItsDescriptor() throws {
        let file = root.appending(path: "allowed/media.iso")
        try Data("iso".utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        #expect(files.path(of: HandedFile(handle: handle, name: "media.iso")) == file.path)
        try? FileManager.default.removeItem(at: root)
    }

    // An ISO opened through a link is the file it leads to, which the person approves (ADR-0047).
    @Test func aFileHandedThroughALinkIsTheFileItLeadsTo() throws {
        let file = root.appending(path: "outside/Win11_25H2_English_Arm64.iso")
        try Data("iso".utf8).write(to: file)
        let link = root.appending(path: "allowed/win.iso")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let handle = try FileHandle(forReadingFrom: link)
        #expect(files.path(of: HandedFile(handle: handle, name: "win.iso")) == file.path)
        try? FileManager.default.removeItem(at: root)
    }
}
