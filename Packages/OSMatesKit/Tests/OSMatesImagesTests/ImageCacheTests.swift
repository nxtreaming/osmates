import CryptoKit
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

@Suite(.timeLimit(.minutes(1))) final class ImageCacheTests {
    let root: URL
    let cache: ImageCache

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-images-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "vendor"), withIntermediateDirectories: true)
        cache = ImageCache(directory: root.appending(path: "cache", directoryHint: .isDirectory))
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // A 128 MiB disk with data at the start and at 64 MiB, and zeros elsewhere. APFS keeps large holes only: it
    // fills gaps of a few MiB between writes with zeros, so the gaps here are tens of MiB, as a file system's free
    // space is.
    func diskBytes() -> Data {
        var disk = Data(repeating: 0, count: 128 << 20)
        disk.replaceSubrange(0..<512, with: Data(repeating: 0xAB, count: 512))
        disk.replaceSubrange((64 << 20)..<(64 << 20) + 4096, with: Data(repeating: 0xCD, count: 4096))
        return disk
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
        let base = try await cache.baseImage(of: image) { _ in }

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
        let base = try await cache.baseImage(of: image) { _ in }
        #expect(try Data(contentsOf: base.url) == diskBytes())
        #expect(try allocatedBytes(base.url) < 16 << 20)
    }

    @Test func reusesTheCachedDisk() async throws {
        let image = try publish(diskBytes(), as: "disk.raw", format: .raw)
        let first = try await cache.baseImage(of: image) { _ in }
        try FileManager.default.removeItem(at: image.url)
        let second = try await cache.baseImage(of: image) { _ in }
        #expect(second == first)
    }

    // Offline, the newest cached image of the file the catalog names; an entry whose file changed has none.
    @Test func usesTheCachedDiskOfTheSameFileOffline() async throws {
        let image = try publish(diskBytes(), as: "disk.raw", format: .raw)
        let cached = try await cache.baseImage(of: image) { _ in }
        try FileManager.default.removeItem(at: image.checksums)
        let offline = try await cache.baseImage(of: image) { _ in }
        #expect(offline.digest == cached.digest)
        #expect(offline.url.resolvingSymlinksInPath().path == cached.url.resolvingSymlinksInPath().path)
        #expect(await cache.isCached(image))

        var changed = image
        changed.url = image.url.deletingLastPathComponent().appending(path: "generic.raw")
        #expect(await !cache.isCached(changed))
        await #expect(throws: ImageError.self) { try await cache.baseImage(of: changed) { _ in } }
    }

    @Test func deletesADownloadThatDoesNotMatchItsChecksum() async throws {
        let wrong = String(repeating: "0", count: 128)
        let image = try publish(diskBytes(), as: "disk.raw", format: .raw, listedDigest: wrong)
        await #expect(throws: ImageError.self) { try await cache.baseImage(of: image) { _ in } }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: cache.directory.path)) ?? []
        #expect(entries.isEmpty)
    }

    @Test func reportsAnImageTheChecksumsDoNotList() async throws {
        var image = try publish(diskBytes(), as: "disk.raw", format: .raw)
        image.url = image.url.deletingLastPathComponent().appending(path: "other.raw")
        await #expect(throws: ImageError.self) { try await cache.baseImage(of: image) { _ in } }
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
        await #expect(throws: ImageError.memberMissing("disk.raw")) { try await cache.baseImage(of: image) { _ in } }
    }
}
