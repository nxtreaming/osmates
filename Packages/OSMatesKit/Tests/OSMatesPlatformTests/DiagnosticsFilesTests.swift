import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

// The archive goes in whole, mode 0600: the command line never over another file, the app over the file the person
// chose to replace (ADR-0100 point 1).
@Suite final class DiagnosticsFilesTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "diagnostics-files-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func mode(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    @Test func createsANewFileOnly() throws {
        let file = root.appending(path: "a.zip")
        try DiagnosticsFiles.createNew(at: file, contents: Data("one".utf8))
        #expect(try Data(contentsOf: file) == Data("one".utf8) && (try mode(file)) == 0o600)
        // OSMates' own files, not a guest's: no quarantine (ADR-0129 point 2).
        #expect(QuarantineReading.properties(of: file) == nil)
        #expect(throws: POSIXError.self) { try DiagnosticsFiles.createNew(at: file, contents: Data("two".utf8)) }
        let link = root.appending(path: "link.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appending(path: "elsewhere"))
        #expect(throws: POSIXError.self) { try DiagnosticsFiles.createNew(at: link, contents: Data("x".utf8)) }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "elsewhere").path))
    }

    @Test func replacesAFileWhole() throws {
        let file = root.appending(path: "b.zip")
        try Data(repeating: 0x41, count: 4096).write(to: file)
        try DiagnosticsFiles.replace(at: file, contents: Data("new".utf8))
        #expect(try Data(contentsOf: file) == Data("new".utf8) && (try mode(file)) == 0o600)
        let fresh = root.appending(path: "c.zip")
        try DiagnosticsFiles.replace(at: fresh, contents: Data("first".utf8))
        #expect(try Data(contentsOf: fresh) == Data("first".utf8))
        #expect(QuarantineReading.properties(of: file) == nil && QuarantineReading.properties(of: fresh) == nil)
    }

    @Test func leavesTheFileWhenTheWriteFails() throws {
        let folder = root.appending(path: "locked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "d.zip")
        try Data("kept".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        #expect(throws: (any Error).self) { try DiagnosticsFiles.replace(at: file, contents: Data("new".utf8)) }
        #expect(try Data(contentsOf: file) == Data("kept".utf8))
    }
}
