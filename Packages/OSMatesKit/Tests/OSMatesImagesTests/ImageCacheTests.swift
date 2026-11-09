import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

@Suite(.timeLimit(.minutes(1))) final class ImageCacheTests {
    let root: URL
    let cache: ImageCache

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-images-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "vendor"), withIntermediateDirectories: true)
        cache = ImageCache(
            directory: root.appending(path: "cache", directoryHint: .isDirectory), unpacker: .inThisProcess)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // A 128 MiB disk a new machine starts, with data at 64 MiB too, and zeros elsewhere. APFS keeps large holes only:
    // it fills gaps of a few MiB between writes with zeros, so the gaps here are tens of MiB, as a file system's free
    // space is.
    func diskBytes() -> Data {
        SyntheticImages.bootableDisk(size: 128 << 20, extra: [(64 << 20, Data(repeating: 0xCD, count: 4096))])
    }

    // Publishes `file` with a SHA512SUMS list next to it, as vendors do.
    func publish(_ data: Data, as name: String, format: ImageFormat, listedDigest: String? = nil) throws -> GuestImage {
        let vendor = root.appending(path: "vendor")
        try data.write(to: vendor.appending(path: name))
        let hex = listedDigest ?? SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try Data("\(hex)  \(name)\n".utf8).write(to: vendor.appending(path: "SHA512SUMS"))
        return GuestImage(
            id: "test", title: "Test", url: vendor.appending(path: name),
            checksums: vendor.appending(path: "SHA512SUMS"),
            digestAlgorithm: .sha512, format: format)
    }

    func allocatedBytes(_ url: URL) throws -> Int {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return Int(info.st_blocks) * 512
    }

    @Test func keepsARawImageAsASparseReadOnlyDisk() async throws {
        let image = try publish(diskBytes(), as: "disk.raw", format: .raw)
        let base = try await cache.baseImage(of: image, limit: .max) { _ in }

        #expect(try Data(contentsOf: base.url) == diskBytes())
        #expect(try allocatedBytes(base.url) < 16 << 20)
        #expect(try FileManager.default.attributesOfItem(atPath: base.url.path)[.posixPermissions] as? Int == 0o444)
        #expect(base.digest.algorithm == .sha512)
        // The download is gone once the disk is in the cache.
        let entries = try FileManager.default.contentsOfDirectory(atPath: cache.directory.path)
        #expect(entries == ["sha512-\(base.digest.hex)"])
    }

    @Test func unpacksTheDiskFromAnXZTarArchive() async throws {
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try diskBytes().write(to: staging.appending(path: "disk.raw"))
        let archive = root.appending(path: "image.tar.xz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-cJf", archive.path, "-C", staging.path, "disk.raw"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)

        let image = try publish(Data(contentsOf: archive), as: "image.tar.xz", format: .tarXZ(member: "disk.raw"))
        let base = try await cache.baseImage(of: image, limit: .max) { _ in }
        #expect(try Data(contentsOf: base.url) == diskBytes())
        #expect(try allocatedBytes(base.url) < 16 << 20)
    }

    // An installer's ISO is checked against the digest the catalog pins, with no checksum file, and kept as downloaded
    // (ADR-0156).
    @Test func keepsAnInstallersISOAsDownloaded() async throws {
        let vendor = root.appending(path: "vendor")
        let iso = Data(repeating: 0x43, count: 3 << 20) + Data("CD001".utf8)
        try iso.write(to: vendor.appending(path: "installer.iso"))
        let hex = SHA256.hash(data: iso).map { String(format: "%02x", $0) }.joined()
        let digest = FileDigest(algorithm: .sha256, hex: hex)
        let image = GuestImage(
            id: "test", title: "Test", url: vendor.appending(path: "installer.iso"), digest: digest,
            digestAlgorithm: .sha256, format: .iso)
        let steps = Locked<[CreationStep]>([])
        let base = try await cache.baseImage(of: image, limit: .max) { step in steps.withLock { $0.append(step) } }

        #expect(base.digest == digest)
        #expect(try Data(contentsOf: base.url) == iso)
        #expect(base.info.format == .raw && base.info.virtualSize == UInt64(iso.count))
        #expect(try FileManager.default.attributesOfItem(atPath: base.url.path)[.posixPermissions] as? Int == 0o444)
        #expect(steps.value.contains(.verifying) && !steps.value.contains(.unpacking), "\(steps.value)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.directory.path) == ["sha256-\(digest.hex)"])
        #expect(await cache.isCached(image))
        try FileManager.default.removeItem(at: image.url)
        #expect(try await cache.baseImage(of: image, limit: .max) { _ in } == base, "the cached ISO, offline too")
    }

    @Test func refusesAnISOThatIsNotThePinnedOne() async throws {
        let vendor = root.appending(path: "vendor")
        try Data(repeating: 0x43, count: 1 << 20).write(to: vendor.appending(path: "installer.iso"))
        let image = GuestImage(
            id: "test", title: "Test", url: vendor.appending(path: "installer.iso"),
            digest: FileDigest(algorithm: .sha256, hex: String(repeating: "0", count: 64)), digestAlgorithm: .sha256,
            format: .iso)
        await #expect(throws: ImageError.self) { try await cache.baseImage(of: image, limit: .max) { _ in } }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: cache.directory.path)) ?? []).isEmpty)
        #expect(await !cache.isCached(image))
    }

    @Test func reusesTheCachedDisk() async throws {
        let image = try publish(diskBytes(), as: "disk.raw", format: .raw)
        let first = try await cache.baseImage(of: image, limit: .max) { _ in }
        try FileManager.default.removeItem(at: image.url)
        let second = try await cache.baseImage(of: image, limit: .max) { _ in }
        #expect(second == first)
    }

    // Offline, the newest cached image of the file the catalog names; an entry whose file changed has none.
    @Test func usesTheCachedDiskOfTheSameFileOffline() async throws {
        let image = try publish(diskBytes(), as: "disk.raw", format: .raw)
        let cached = try await cache.baseImage(of: image, limit: .max) { _ in }
        try FileManager.default.removeItem(at: try #require(image.checksums))
        let offline = try await cache.baseImage(of: image, limit: .max) { _ in }
        #expect(offline.digest == cached.digest)
        #expect(offline.url.resolvingSymlinksInPath().path == cached.url.resolvingSymlinksInPath().path)
        #expect(await cache.isCached(image))

        var changed = image
        changed.url = image.url.deletingLastPathComponent().appending(path: "generic.raw")
        #expect(await !cache.isCached(changed))
        await #expect(throws: ImageError.self) { try await cache.baseImage(of: changed, limit: .max) { _ in } }
    }

    @Test func deletesADownloadThatDoesNotMatchItsChecksum() async throws {
        let wrong = String(repeating: "0", count: 128)
        let image = try publish(diskBytes(), as: "disk.raw", format: .raw, listedDigest: wrong)
        await #expect(throws: ImageError.self) { try await cache.baseImage(of: image, limit: .max) { _ in } }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: cache.directory.path)) ?? []
        #expect(entries.isEmpty)
    }

    @Test func reportsAnImageTheChecksumsDoNotList() async throws {
        var image = try publish(diskBytes(), as: "disk.raw", format: .raw)
        image.url = image.url.deletingLastPathComponent().appending(path: "other.raw")
        await #expect(throws: ImageError.self) { try await cache.baseImage(of: image, limit: .max) { _ in } }
    }

    @Test func reportsAMissingArchiveMember() async throws {
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: staging.appending(path: "readme"))
        let archive = root.appending(path: "image.tar.xz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-cJf", archive.path, "-C", staging.path, "readme"]
        try tar.run()
        tar.waitUntilExit()
        let image = try publish(Data(contentsOf: archive), as: "image.tar.xz", format: .tarXZ(member: "disk.raw"))
        await #expect(throws: ServiceError.unsupportedImage(.noDisk)) {
            try await cache.baseImage(of: image, limit: .max) { _ in }
        }
    }

    // MARK: - Disk images the person hands over (ADR-0090)

    func handed(_ data: Data, named name: String = "alpine.qcow2") throws -> HandedFile {
        try FakeHandedFiles.make(data, named: name)
    }

    @Test func hashesAHandedFileAndClonesItsEntryTheSecondTime() async throws {
        let image = SyntheticImages.qcow2(diskBytes())
        let first = try handed(image)
        let base = try await cache.diskImage(.file(name: "alpine.qcow2"), file: first, digest: nil, limit: .max) { _ in
        }
        let digest = FileDigest(
            algorithm: .sha256, hex: SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined())
        #expect(base.digest == digest && base.info.format == .qcow2 && base.info.virtualSize == 128 << 20)
        #expect(try Data(contentsOf: base.url) == diskBytes())
        let inode = try FileManager.default.attributesOfItem(atPath: base.url.path)[.systemFileNumber] as? Int
        let again = try await cache.diskImage(
            .file(name: "copy.qcow2"), file: try handed(image, named: "copy.qcow2"), digest: nil, limit: .max
        ) { _ in }
        #expect(again == base)
        #expect(try FileManager.default.attributesOfItem(atPath: again.url.path)[.systemFileNumber] as? Int == inode)
        // A resumed creation finds its entry by the digest it recorded, without the file.
        #expect(
            try await cache.diskImage(.file(name: "alpine.qcow2"), file: nil, digest: digest, limit: .max) { _ in }
                == base)
        let record = try String(
            contentsOf: base.url.deletingLastPathComponent().appending(path: "image.json"), encoding: .utf8)
        #expect(record.contains("\"image\":\"linux\"") && record.contains("alpine.qcow2"))
        #expect(await cache.isCached(digest))
    }

    // An entry whose record lacks what the unpacker found is no entry: the file is unpacked again into its place.
    @Test func unpacksAgainOverAnEntryWithoutAWholeRecord() async throws {
        let image = SyntheticImages.qcow2(diskBytes())
        let base = try await cache.diskImage(
            .file(name: "a.qcow2"), file: try handed(image), digest: nil, limit: .max
        ) { _ in }
        let recordURL = base.url.deletingLastPathComponent().appending(path: "image.json")
        var record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: Any])
        record["format"] = nil
        record["virtualSize"] = nil
        try JSONSerialization.data(withJSONObject: record).write(to: recordURL)
        #expect(await !cache.isCached(base.digest))
        await #expect(throws: DiskImageFileNeeded(file: "a.qcow2")) {
            _ = try await cache.diskImage(.file(name: "a.qcow2"), file: nil, digest: base.digest, limit: .max) { _ in }
        }
        let again = try await cache.diskImage(
            .file(name: "a.qcow2"), file: try handed(image), digest: base.digest, limit: .max
        ) { _ in }
        #expect(again == base)
        #expect(await cache.isCached(base.digest))
    }

    @Test func refusesAHandedFileThatChangesWhileItIsRead() async throws {
        let image = SyntheticImages.qcow2(diskBytes())
        let path = root.appending(path: "changing.qcow2")
        try image.write(to: path)
        let info = DiskImageInfo(format: .qcow2, fileSize: UInt64(image.count), virtualSize: 1 << 30, bootLoader: "x")
        let line = String(decoding: try JSONEncoder().encode(ImageUnpacker.Outcome.unpacked(info)), as: UTF8.self)
        // A stub of the unpacker that writes a disk and changes the file meanwhile.
        let stub = root.appending(path: "unpacker.sh")
        try Data(
            "#!/bin/sh\nprintf x >> '\(path.path)'\n: > \"$3/disk.img\"\nprintf '%s\\n' '\(line)'\n".utf8
        ).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let stubbed = ImageCache(
            directory: root.appending(path: "stubbed", directoryHint: .isDirectory),
            unpacker: ImageUnpacker(executable: stub))
        let file = HandedFile(handle: try FileHandle(forReadingFrom: path), name: "changing.qcow2")
        await #expect(throws: ServiceError.imageChanged("changing.qcow2")) {
            _ = try await stubbed.diskImage(.file(name: "changing.qcow2"), file: file, digest: nil, limit: .max) { _ in
            }
        }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: stubbed.directory.path)) ?? []
        #expect(entries.filter { $0.hasPrefix("sha256-") }.isEmpty)
    }

    @Test func refusesAnImageThatDoesNotBootWithItsReason() async throws {
        var disk = diskBytes()
        disk.replaceSubrange(0..<(1 << 20), with: Data(count: 1 << 20))
        await #expect(throws: ServiceError.unsupportedImage(.noPartitionTable)) {
            _ = try await cache.diskImage(
                .file(name: "blank.raw"), file: try handed(disk, named: "blank.raw"), digest: nil, limit: .max
            ) { _ in }
        }
        await #expect(throws: ServiceError.unsupportedImage(.x86Only)) {
            let esp = SyntheticDisk.fat(sectors: 8 << 11, kind: .fat12, files: [SyntheticDisk.x86Loader]).bytes
            let amd64 = SyntheticDisk.gpt(
                size: 34 << 20,
                partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 2048, volume: esp)])
            _ = try await cache.diskImage(
                .file(name: "amd64.raw"), file: try handed(amd64, named: "amd64.raw"), digest: nil, limit: .max
            ) { _ in }
        }
    }

    @Test func inspectsAHandedImageWithoutWritingIt() async throws {
        let info = try await cache.inspect(try handed(SyntheticImages.qcow2(diskBytes())))
        #expect(info.format == .qcow2 && info.virtualSize == 128 << 20 && info.bootLoader != nil)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: cache.directory.path)) ?? []
        #expect(entries.isEmpty, "\(entries)")
        let xz = try await cache.inspect(try handed(try SyntheticImages.xz(diskBytes())))
        #expect(xz == DiskImageInfo(format: .xz, fileSize: xz.fileSize))
    }
}
