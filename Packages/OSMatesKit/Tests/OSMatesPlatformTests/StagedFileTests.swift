import Foundation
import Testing

@testable import OSMatesPlatform

// Save Preparation Disc… writes beside the file the person chose and replaces it only once the disc is whole.
@Suite final class StagedFileTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "staged-file-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    @Test func replacesTheChosenFileOnlyOnCommit() throws {
        let file = root.appending(path: "OSMATES.iso")
        try Data("kept".utf8).write(to: file)
        let staged = try StagedFile(replacing: file)
        try staged.handle.write(contentsOf: Data("disc".utf8))
        #expect(try Data(contentsOf: file) == Data("kept".utf8))

        try staged.commit()

        #expect(try Data(contentsOf: file) == Data("disc".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o644)
    }

    @Test func aDiscardedWriteLeavesTheChosenFile() throws {
        let file = root.appending(path: "OSMATES.iso")
        try Data("kept".utf8).write(to: file)
        let staged = try StagedFile(replacing: file)
        try staged.handle.write(contentsOf: Data("half a dis".utf8))

        staged.discard()

        #expect(try Data(contentsOf: file) == Data("kept".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["OSMATES.iso"])
    }

    @Test func createsTheFileWhereNoneWas() throws {
        let file = root.appending(path: "new.iso")
        let staged = try StagedFile(replacing: file)
        try staged.handle.write(contentsOf: Data("disc".utf8))
        #expect(!FileManager.default.fileExists(atPath: file.path))

        try staged.commit()

        #expect(try Data(contentsOf: file) == Data("disc".utf8))
    }

    @Test func aDiscardWithoutAFileLeavesNone() throws {
        let file = root.appending(path: "never.iso")
        let staged = try StagedFile(replacing: file)

        staged.discard()

        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
