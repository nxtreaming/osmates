import Foundation
import OSMatesDomain
import OSMatesProcess
import Testing

@testable import OSMatesImages

// A conversion diskutil refuses keeps its command, exit status and words, with a script in diskutil's place
// (ADR-0244).
@Suite(.timeLimit(.minutes(1))) final class ASIFConversionTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-asif-conversion-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aConversionDiskutilRefusesKeepsItsWords() throws {
        let diskutil = root.appending(path: "diskutil")
        try Data("#!/bin/sh\necho 'Error: -69808 Some information was unavailable' >&2\nexit 1\n".utf8)
            .write(to: diskutil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: diskutil.path)
        let source = root.appending(path: "disk.asif")
        try Data("shdw".utf8).write(to: source)
        let disk = root.appending(path: "disk.img")

        let failure = ToolFailure(
            command: ToolFailure.command(
                diskutil, ["image", "--stdinpassphrase", "create", "from", "--format", "RAW", source.path, disk.path]),
            end: .exited(1), said: "Error: -69808 Some information was unavailable")
        #expect(throws: ImageError.unpackerFailed("The ASIF image could not be converted: \(failure)")) {
            try ASIFImage.convert(source, to: disk, diskutil: diskutil, stop: nil)
        }
    }
}
