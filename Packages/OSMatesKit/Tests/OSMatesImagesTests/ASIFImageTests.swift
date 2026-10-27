import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// ASIF images become RAW disks through `diskutil image create from`, which attaches nothing; an encrypted one fails
// instead of asking for a passphrase, and a cancel ends diskutil (ADR-0090). No machine runs.
@Suite(.serialized, .timeLimit(.minutes(1))) final class ASIFImageTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-asif-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func diskutil(_ arguments: [String], input: String? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = ASIFImage.diskutil
        process.arguments = arguments
        let pipe = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        if let input {
            pipe.fileHandleForWriting.write(Data(input.utf8))
            try pipe.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    // diskutil copies what a file system it knows uses, so the test's bytes are a file's, as on the vendors' disks.
    @Test func convertsAnASIFImageBackToTheSameDisk() throws {
        let esp = SyntheticDisk.fat(
            sectors: 8 << 11, kind: .fat12,
            files: [
                SyntheticDisk.arm64Loader,
                SyntheticDisk.File("EFI/BOOT/extra.bin", Data(repeating: 0x77, count: 1 << 20)),
            ]
        ).bytes
        let disk = SyntheticDisk.gpt(
            size: 64 << 20,
            partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 2048, volume: esp)])
        let raw = root.appending(path: "disk.raw")
        try SyntheticImages.writeSparse(disk, to: raw)
        let asif = root.appending(path: "disk.asif")
        #expect(try diskutil(["image", "create", "from", "--format", "ASIF", raw.path, asif.path]) == 0)
        let head = try FileHandle(forReadingFrom: asif)
        defer { try? head.close() }
        #expect(try head.read(upToCount: 4) == Data("shdw".utf8))

        let folder = root.appending(path: "staging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let info = try ImageUnpacker.unpack(
            head, into: folder, options: ImageUnpacker.Options(format: nil, limit: .max, check: false),
            diskutil: ASIFImage.diskutil, stop: StopSignal())
        let unpacked = folder.appending(path: ImageUnpacker.diskName)
        #expect(info.format == .asif && info.bootLoader != nil)
        #expect(SHA256.hash(data: try Data(contentsOf: unpacked)) == SHA256.hash(data: disk))
        var status = stat()
        stat(unpacked.path, &status)
        #expect(Int(status.st_blocks) * 512 < 16 << 20, "the zeros the conversion wrote are holes")
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: ImageUnpacker.asifCopyName).path))
    }

    @Test func refusesAnEncryptedImageWithoutAskingForAPassphrase() throws {
        let encrypted = root.appending(path: "encrypted.asif")
        let created = try diskutil(
            [
                "image", "create", "blank", "--encrypt", "--stdinpassphrase", "--format", "ASIF", "--size", "64m",
                "--fs", "None", encrypted.path,
            ], input: "osmates-test")
        try #require(created == 0)
        let handle = try FileHandle(forReadingFrom: encrypted)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: DiskImageFormat.headLength) ?? Data()
        #expect(throws: DiskImageProblem.encryptedAppleImage) {
            try DiskImageFormat.detect(head: head, tail: Data(), size: 64 << 20)
        }
        let started = ContinuousClock.now
        #expect {
            try ASIFImage.convert(encrypted, to: root.appending(path: "out.img"), stop: nil)
        } throws: { error in
            if case ImageError.unpackerFailed(let reason) = error { reason.contains("Passphrase") } else { false }
        }
        #expect(ContinuousClock.now - started < .seconds(20), "no prompt waits for input")
    }

    @Test func aCancelEndsDiskutil() async throws {
        let marker = root.appending(path: "diskutil.pid")
        let stub = root.appending(path: "diskutil-stub.sh")
        try Data("#!/bin/sh\necho $$ > '\(marker.path)'\nexec /bin/sleep 30\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let image = root.appending(path: "fake.asif")
        try (Data("shdw".utf8) + Data(count: 1 << 20)).write(to: image)
        let folder = root.appending(path: "staging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = try FileHandle(forReadingFrom: image)
        defer { try? input.close() }
        let unpacker = ImageUnpacker(mode: .inProcess(diskutil: stub))
        let run = Task {
            try await unpacker.run(
                input, into: folder, options: ImageUnpacker.Options(format: nil, limit: .max, check: false))
        }
        var pid: Int32?
        for _ in 0..<100 where pid == nil {
            try await Task.sleep(for: .milliseconds(50))
            pid = (try? String(contentsOf: marker, encoding: .utf8)).flatMap {
                Int32($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        let started = try #require(pid)
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(kill(started, 0) == -1, "the stub diskutil is gone")
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}
