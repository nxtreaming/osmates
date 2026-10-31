import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// osmatesd's third child reads a handed ISO through its descriptor, which `hdiutil makehybrid` writes here from a
// folder with a WIM's header and image list (ADR-0115).
@Suite(.serialized, .timeLimit(.minutes(2))) final class WindowsMediaReaderTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-windows-media-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var probe: URL {
        Bundle(for: WindowsMediaReaderTests.self).bundleURL.deletingLastPathComponent()
            .appending(path: "OSMatesUnpackerProbe")
    }

    // An image of a folder with these files, written as hdiutil writes it.
    func image(_ files: [String: Data], format: [String] = ["-udf", "-udf-version", "1.50"]) throws -> URL {
        let folder = root.appending(path: "folder-\(UUID().uuidString)", directoryHint: .isDirectory)
        for (path, data) in files {
            let file = folder.appending(path: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let output = root.appending(path: "image-\(UUID().uuidString).iso")
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = ["makehybrid", "-quiet", "-o", output.path] + format + [folder.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return output
    }

    static let wim = Data(WindowsMediaSamples.wim())

    func read(_ image: URL, child: Bool) async throws -> WindowsMediaReading {
        let handle = try FileHandle(forReadingFrom: image)
        defer { try? handle.close() }
        let reader = child ? WindowsMediaReader(executable: probe) : WindowsMediaReader.inThisProcess
        return try await reader.read(handle)
    }

    @Test(arguments: [false, true]) func readsTheImageListOfAUDFImage(child: Bool) async throws {
        for version in ["1.02", "1.50"] {
            let image = try image(
                ["sources/install.wim": Self.wim, "bootmgr.efi": Data("b".utf8)],
                format: ["-udf", "-udf-version", version])
            #expect(try await read(image, child: child) == .media(WindowsMediaSamples.microsoft26300), "\(version)")
        }
        let esd = try image(["sources/install.esd": Self.wim])
        #expect(try await read(esd, child: child).media?.imageFile == .esd)
        let split = try image(["sources/install.swm": Self.wim])
        #expect(try await read(split, child: child) == .unsuitable(.splitImage))
        let none = try image(["setup.exe": Data("MZ".utf8)])
        #expect(try await read(none, child: child) == .unsuitable(.noWindowsImage))
        let iso9660 = try image(["sources/install.wim": Self.wim], format: ["-iso", "-joliet"])
        #expect(try await read(iso9660, child: child) == .unsuitable(.notUDF))
    }

    // pread only: the offset a handed file shares with the person's process stays where it was (ADR-0047).
    @Test func leavesTheDescriptorsOffsetAlone() async throws {
        let image = try image(["sources/install.wim": Self.wim])
        let handle = try FileHandle(forReadingFrom: image)
        defer { try? handle.close() }
        try handle.seek(toOffset: 7)
        _ = try await WindowsMediaReader(executable: probe).read(handle)
        _ = try await WindowsMediaReader.inThisProcess.read(handle)
        #expect(try handle.offset() == 7)
    }

    // A line out of bounds, as a child taken over would print, fails the reading; so does a child that prints none.
    @Test func checksTheChildsLineAgain() async throws {
        let image = try image(["sources/install.wim": Self.wim])
        let line = String(
            decoding: try JSONEncoder().encode(WindowsMediaReading.media(WindowsMediaSamples.microsoft26300)),
            as: UTF8.self
        ).replacingOccurrences(of: "\"Core\"", with: "\"Core <b>\"")
        for (name, body) in [("bad", "echo '\(line)'"), ("silent", "exit 0"), ("trap", "kill -TRAP $$")] {
            let script = root.appending(path: "\(name).sh")
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            let handle = try FileHandle(forReadingFrom: image)
            await #expect(throws: ImageError.self, "\(name)") {
                try await WindowsMediaReader(executable: script).read(handle)
            }
            try handle.close()
        }
    }

    // osmatesd's cancel ends the child.
    @Test func aCancelEndsTheChild() async throws {
        let pids = root.appending(path: "pids")
        let script = root.appending(path: "sleeper.sh")
        try Data("#!/bin/sh\necho $$ >> '\(pids.path)'\nexec /bin/sleep 30\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let image = try image(["sources/install.wim": Self.wim])
        let handle = try FileHandle(forReadingFrom: image)
        defer { try? handle.close() }
        let reading = Task { try await WindowsMediaReader(executable: script).read(handle) }
        for _ in 0..<600 where (try? String(contentsOf: pids, encoding: .utf8))?.hasSuffix("\n") != true {
            try await Task.sleep(for: .milliseconds(50))
        }
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await reading.value }
        let pid = try #require(
            Int32(String(contentsOf: pids, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        for _ in 0..<100 where kill(pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(kill(pid, 0) != 0)
    }

    // ImageCache reads through the same child as the unpacker, and maps its failures as the unpacker's.
    @Test func theCacheReadsThroughTheUnpackersChild() async throws {
        let image = try image(["sources/install.wim": Self.wim])
        let cache = ImageCache(directory: root.appending(path: "cache"), unpacker: ImageUnpacker(executable: probe))
        let reading = try await cache.windowsMedia(
            of: HandedFile(handle: FileHandle(forReadingFrom: image), name: "a.iso"))
        #expect(reading == .media(WindowsMediaSamples.microsoft26300))
    }
}
