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

    // Only the lookup's own failure, its words and EXIT_FAILURE, is said as it said it (ADR-0244).
    @Test func anyOtherEndOfTheLookupSaysTheCommandAndHowItEnded() async throws {
        let command = root.appending(path: "lookup").path + " --latest-restore-image"
        let silent = try lookup(status: 1)
        await #expect(throws: ImageError.restoreImageLookupFailed("\(command) exited with status 1.")) {
            try await silent.latest()
        }
        let other = try lookup(saying: "Illegal instruction", status: 3)
        await #expect(
            throws: ImageError.restoreImageLookupFailed("\(command) exited with status 3: Illegal instruction")
        ) {
            try await other.latest()
        }
        let missing = RestoreImages(executable: root.appending(path: "missing"))
        await #expect {
            try await missing.latest()
        } throws: { error in
            guard case ImageError.restoreImageLookupFailed(let reason) = error else { return false }
            return reason.hasPrefix(root.appending(path: "missing").path + " --latest-restore-image could not start: ")
        }
    }

    // ADR-0132: osmatesd answers only for a small regular file that Virtualization.framework reads as a model, and the
    // worker decides for anything else. A model that this Mac cannot run must come from another Mac, so valid models
    // need integration coverage.
    @Test func aFileThatIsNotAModelIsNotAnswered() async throws {
        let catalog = RestoreImages(executable: URL(filePath: "/usr/bin/false"))
        let bytes = root.appending(path: "random.bin")
        var generator = SystemRandomNumberGenerator()
        try Data((0..<4096).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).write(to: bytes)
        let link = root.appending(path: "link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: bytes)
        let fifo = root.appending(path: "fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let folder = root.appending(path: "folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let large = root.appending(path: "large.bin")
        try Data(count: RestoreImages.hardwareModelLimit + 1024).write(to: large)

        for file in [bytes, root.appending(path: "missing.bin"), link, fifo, folder, large] {
            let started = ContinuousClock.now
            #expect(await catalog.runs(hardwareModelAt: file) == nil, "\(file.lastPathComponent)")
            #expect(ContinuousClock.now - started < .seconds(5), "\(file.lastPathComponent) answered at once")
        }
    }

    // What the framework is handed: the bytes of a regular file up to the limit, and nothing through a link, past the
    // limit or from a FIFO that holds bytes. No model can be made here, so the guard is checked on its own.
    @Test func onlyASmallRegularFileIsRead() throws {
        let limit = 64
        func file(_ name: String, _ count: Int) throws -> (URL, Data) {
            let url = root.appending(path: name)
            let data = Data((0..<count).map { UInt8(1 + $0 % 255) })
            try data.write(to: url)
            return (url, data)
        }
        let (small, smallData) = try file("small.bin", 32)
        let (full, fullData) = try file("full.bin", limit)
        let (over, _) = try file("over.bin", limit + 1)
        let link = root.appending(path: "link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: small)
        // A FIFO whose writer wrote and left reads as bytes and an end, as a file does; a reader keeps the bytes.
        let fifo = root.appending(path: "fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let reader = open(fifo.path, O_RDONLY | O_NONBLOCK)
        defer { close(reader) }
        let writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
        #expect(reader >= 0 && writer >= 0)
        #expect(smallData.withUnsafeBytes { write(writer, $0.baseAddress, $0.count) } == smallData.count)
        close(writer)

        #expect(RestoreImages.smallRegularFile(at: small, limit: limit) == smallData)
        #expect(RestoreImages.smallRegularFile(at: full, limit: limit) == fullData)
        #expect(RestoreImages.smallRegularFile(at: over, limit: limit) == nil)
        #expect(RestoreImages.smallRegularFile(at: link, limit: limit) == nil, "a link is not followed")
        #expect(RestoreImages.smallRegularFile(at: fifo, limit: limit) == nil, "a FIFO is not a regular file")
        #expect(RestoreImages.smallRegularFile(at: root, limit: limit) == nil)
    }

    @Test func aLookupThatPrintsNoImageFails() async throws {
        let catalog = try lookup(printing: "macOS")
        let error = await #expect(throws: ImageError.self) { try await catalog.latest() }
        #expect(
            error?.description.hasPrefix("The lookup printed no restore image") == true, "\(String(describing: error))")
    }
}
