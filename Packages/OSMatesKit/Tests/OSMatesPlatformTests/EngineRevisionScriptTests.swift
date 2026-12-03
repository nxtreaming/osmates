import Foundation
import Testing

// ADR-0093 point 12: the engine's revision counts every byte of the engine's sources and nothing else.
@Suite(.timeLimit(.minutes(2))) struct EngineRevisionScriptTests {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let inputs = [
        "Packages/OSMatesKit/Sources/OSMatesHypervisor", "Packages/OSMatesKit/Sources/OSMatesTPM",
        "Packages/OSMatesKit/Sources/OSMatesFUSE", "Packages/OSMatesCore/Sources/OSMatesDomain/Display.swift",
        "Packages/OSMatesCore/Sources/OSMatesDomain/MachineGeneration.swift", "scripts/build/build-libtpms.sh",
    ]

    let root = FileManager.default.temporaryDirectory.appending(
        path: "osmates-engine-revision-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() throws {
        for input in Self.inputs {
            let copy = root.appending(path: input)
            try FileManager.default.createDirectory(
                at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: Self.repository.appending(path: input), to: copy)
        }
    }

    func revision() throws -> String {
        let process = Process()
        process.executableURL = Self.repository.appending(path: "scripts/build/engine-revision.sh")
        process.arguments = [root.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test func countsTheEnginesSourcesOnly() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try revision()
        #expect(first.count == 64 && first.allSatisfy(\.isHexDigit))
        #expect(try revision() == first, "the same tree gives the same revision")

        try FileManager.default.createDirectory(
            at: root.appending(path: "Packages/OSMatesCore/Sources/OSMatesMCP"), withIntermediateDirectories: true)
        try Data("// another module\n".utf8).write(
            to: root.appending(path: "Packages/OSMatesCore/Sources/OSMatesMCP/A.swift"))
        #expect(try revision() == first, "a file outside the list")

        let source = root.appending(path: "Packages/OSMatesKit/Sources/OSMatesHypervisor/MachineState.swift")
        var bytes = try Data(contentsOf: source)
        bytes[bytes.startIndex] ^= 0x20
        try bytes.write(to: source)
        #expect(try revision() != first, "a changed byte of the engine")
    }
}
