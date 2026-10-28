import Foundation
import OSMatesTesting
import Testing

@Suite struct FuzzCorpusTests {
    // Seeds are written again, and a fixed finding's input stays as it was.
    @Test func writingSeedsKeepsTheFindings() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-fuzz-corpus-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appending(path: "seed-old"))
        try Data([0, 1, 2]).write(to: folder.appending(path: "crash-x"))
        try FuzzCorpus.write([FuzzSeed("new", [7, 8]), FuzzSeed("other", [9])], of: "target", in: root)
        let inputs = try FuzzCorpus.inputs(in: folder)
        #expect(inputs.map { $0.name } == ["crash-x", "seed-new", "seed-other"])
        #expect(inputs.map { $0.bytes } == [[0, 1, 2], [7, 8], [9]])
    }
}
