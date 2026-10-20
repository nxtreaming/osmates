import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

// The newest restore image is looked up in a process of its own, which prints it or says what failed (ADR-0068).
@Suite(.timeLimit(.minutes(1))) final class RestoreImagesTests {
    let root: URL
    let image = RestoreImage(
        url: URL(string: "https://updates.example.com/26A434/restore.ipsw")!, build: "26A434", version: "27.0.1",
        minimumCPUCount: 2, minimumMemorySize: 4 << 30)

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-restore-images-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var arguments: [String] {
        get throws {
            try String(contentsOf: root.appending(path: "arguments"), encoding: .utf8).split(separator: "\n").map(
                String.init)
        }
    }

    func lookup(printing output: String = "", saying error: String = "", status: Int32 = 0) throws -> RestoreImages {
        let script = root.appending(path: "lookup")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > '\(root.appending(path: "arguments").path)'
        printf '%s' '\(output)'
        printf '%s' '\(error)' >&2
        exit \(status)
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return RestoreImages(executable: script)
    }

    @Test func theNewestImageIsLookedUpInAProcessOfItsOwn() async throws {
        let printed = String(decoding: try JSONEncoder().encode(image), as: UTF8.self)
        #expect(try await lookup(printing: printed).latest() == image)
        #expect(try arguments == ["--latest-restore-image"])
    }

    @Test func aFailedLookupSaysWhatFailed() async throws {
        let said = "Error Domain=VZErrorDomain Code=10001 \"Installation service returned an unexpected error.\""
        let catalog = try lookup(saying: said, status: 1)
        await #expect(throws: ImageError.restoreImageLookupFailed(said)) { try await catalog.latest() }
    }

    @Test func aLookupThatSaysNothingGivesItsStatus() async throws {
        let catalog = try lookup(status: 3)
        await #expect(throws: ImageError.restoreImageLookupFailed("The lookup ended with status 3.")) {
            try await catalog.latest()
        }
    }

    @Test func aLookupThatPrintsNoImageFails() async throws {
        let catalog = try lookup(printing: "macOS")
        let error = await #expect(throws: ImageError.self) { try await catalog.latest() }
        #expect(
            error?.description.hasPrefix("The lookup printed no restore image") == true, "\(String(describing: error))")
    }
}
