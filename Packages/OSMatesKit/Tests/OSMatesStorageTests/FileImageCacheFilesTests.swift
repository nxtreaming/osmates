import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// The image cache's items on disk, moved by copies read back whole before they take their names (ADR-0068). The
// tests take two folders of one volume as two volumes, so that the copies run.
@Suite(.timeLimit(.minutes(1))) final class FileImageCacheFilesTests {
    let root: URL
    let source: URL
    let target: URL
    let files = FileImageCacheFiles(oneVolume: { _, _ in false })

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-image-cache-files-\(UUID().uuidString)", directoryHint: .isDirectory)
        source = root.appending(path: "Images", directoryHint: .isDirectory)
        target = root.appending(path: "Drive Images", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // An entry as the cache leaves it: read-only files beside the record, the disk sparse with data at 0 and 32 MiB.
    @discardableResult
    func entry(_ name: String, in folder: URL) throws -> URL {
        let entry = folder.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: entry.appending(path: ImageCacheLayout.recordName))
        let disk = entry.appending(path: "disk.img")
        FileManager.default.createFile(atPath: disk.path, contents: nil)
        let handle = try FileHandle(forWritingTo: disk)
        try handle.write(contentsOf: Data(repeating: 0xAB, count: 1 << 20))
        try handle.seek(toOffset: 32 << 20)
        try handle.write(contentsOf: Data(repeating: 0xCD, count: 1 << 20))
        try handle.truncate(atOffset: 64 << 20)
        try handle.close()
        for file in [disk, entry.appending(path: ImageCacheLayout.recordName)] {
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        }
        return entry
    }

    func partial(_ name: String, bytes: Int, in folder: URL) throws -> URL {
        let file = folder.appending(path: "\(name).\(ImageCacheLayout.partialExtension)")
        try Data(repeating: 0x5A, count: bytes).write(to: file)
        return file
    }

    func allocated(_ url: URL) throws -> Int {
        var status = stat()
        guard stat(url.path, &status) == 0 else { throw CocoaError(.fileReadUnknown) }
        return Int(status.st_blocks) * 512
    }

    func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    @Test func tellsTheCachesItemsFromThePersonsFiles() throws {
        try entry("macos-25A354", in: source)
        _ = try partial("macos-25B78", bytes: 4096, in: source)
        try FileManager.default.createDirectory(
            at: source.appending(path: "macos-25B78.unpacking"), withIntermediateDirectories: true)
        try Data().write(to: source.appending(path: ".DS_Store"))

        let survey = try #require(try files.survey(source))

        #expect(survey.items == 2 && !survey.holdsOtherFiles && !survey.isInICloud)
        #expect(survey.size >= 2 << 20 + 4096 && survey.size < 8 << 20, "the disk's holes take nothing")

        try Data("notes".utf8).write(to: source.appending(path: "notes.txt"))
        #expect(try files.survey(source)?.holdsOtherFiles == true)
        #expect(try files.survey(root.appending(path: "nowhere")) == nil)
    }

    @Test func copiesEachItemWholeAndCommitsOnceAllAre() async throws {
        let original = try entry("sha512-ab", in: source)
        let part = try partial("macos-25B78", bytes: 3 << 20, in: source)
        let size = try files.copySize(from: source, to: target)
        #expect(size >= (2 << 20) + (3 << 20) && size < (2 << 20) + (3 << 20) + 4096, "the data and the record")

        try await files.copy(from: source, to: target) { _ in }

        #expect(try names(target) == [".macos-25B78.download.moved", ".sha512-ab.moved"])
        #expect(try names(source) == ["macos-25B78.download", "sha512-ab"], "nothing leaves before the commit")

        try files.commit(from: source, to: target)

        #expect(try names(target) == ["macos-25B78.download", "sha512-ab"])
        #expect(try names(source).isEmpty)
        let disk = target.appending(path: "sha512-ab/disk.img")
        #expect(try allocated(disk) < 8 << 20, "the copy keeps the disk's holes")
        let copied = try FileHandle(forReadingFrom: disk)
        try copied.seek(toOffset: 32 << 20)
        #expect(try copied.read(upToCount: 4) == Data(repeating: 0xCD, count: 4))
        try copied.close()
        #expect(try FileManager.default.attributesOfItem(atPath: disk.path)[.posixPermissions] as? Int == 0o444)
        #expect(try Data(contentsOf: target.appending(path: part.lastPathComponent)).count == 3 << 20)
        _ = original
    }

    @Test func aMoveAfterACutOneCopiesOnlyWhatChanged() async throws {
        try entry("sha512-ab", in: source)
        let part = try partial("macos-25B78", bytes: 1 << 20, in: source)
        try await files.copy(from: source, to: target) { _ in }

        // The download went on while the cache stayed where it was.
        let handle = try FileHandle(forWritingTo: part)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x5A, count: 1 << 20))
        try handle.close()

        #expect(try files.copySize(from: source, to: target) == 2 << 20, "the entry's copy is whole and kept")
        try await files.copy(from: source, to: target) { _ in }
        try files.commit(from: source, to: target)
        #expect(try Data(contentsOf: target.appending(path: part.lastPathComponent)).count == 2 << 20)
    }

    @Test func aCancelledCopyLeavesNoHalfCopy() async throws {
        try entry("sha512-ab", in: source)
        let (files, source, target) = (files, source, target)
        let copying = Task { try await files.copy(from: source, to: target) { _ in } }
        copying.cancel()

        await #expect(throws: CancellationError.self) { try await copying.value }

        #expect(try names(target).allSatisfy { !$0.hasSuffix(".moving") })
        #expect(try names(source) == ["sha512-ab"])
    }

    @Test func withinOneVolumeTheCommitRenames() throws {
        let sameVolume = FileImageCacheFiles()
        try entry("sha512-ab", in: source)
        #expect(try sameVolume.copySize(from: source, to: target) == 0)

        try sameVolume.commit(from: source, to: target)

        #expect(try names(target) == ["sha512-ab"] && names(source).isEmpty)
    }

    @Test func anItemTheTargetHoldsAlreadyOnlyLeaves() async throws {
        try entry("sha512-ab", in: source)
        try entry("sha512-ab", in: target)
        #expect(try files.copySize(from: source, to: target) == 0)

        try await files.copy(from: source, to: target) { _ in }
        try files.commit(from: source, to: target)

        #expect(try names(target) == ["sha512-ab"] && names(source).isEmpty)
    }

    @Test func discardsWhatACutMoveCopied() async throws {
        try entry("sha512-ab", in: source)
        try await files.copy(from: source, to: target) { _ in }

        files.discardCopies(in: target)

        #expect(try names(target).isEmpty && names(source) == ["sha512-ab"])
    }

    @Test func makesAFolderWithoutItsParents() throws {
        let folder = root.appending(path: "Drive/Images", directoryHint: .isDirectory)
        #expect(throws: StorageError.self) { try files.makeFolder(folder) }

        try files.makeFolder(target.appending(path: "Images"))
        try files.makeFolder(target.appending(path: "Images"))
        #expect(try names(target) == ["Images"])
    }
}
