import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

// Unpacks real vendor images when they are provided, and compares the disks with a reference. Set
// OSMATES_VENDOR_IMAGES to a folder with the files of the tests it runs:
//
// - `debian-13-generic-arm64.tar.xz`, Debian's `SHA512SUMS`, and `debian.raw` as `tar` extracts it;
// - `ubuntu-26.04-server-cloudimg-arm64.img`, Ubuntu's `SHA256SUMS` and `SHA256SUMS.gpg`, and `ubuntu.raw` as
//   `qemu-img convert -O raw` writes it;
// - `fedora.qcow2`, `alpine.qcow2` and `suse.qcow2`, the vendors' images of ADR-0090, each with a `.raw` that
//   `qemu-img convert -O raw` writes, and `debian.asif`, which `diskutil image create from --format ASIF` makes of
//   `debian.raw`.
// An ASIF image's conversion took 110 s.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OSMATES_VENDOR_IMAGES"] != nil), .timeLimit(.minutes(10)))
struct VendorImageTests {
    let vendor = URL(
        filePath: ProcessInfo.processInfo.environment["OSMATES_VENDOR_IMAGES"] ?? "/", directoryHint: .isDirectory)

    func has(_ name: String) -> Bool {
        guard FileManager.default.fileExists(atPath: vendor.appending(path: name).path) else {
            Issue.record("\(vendor.path) has no \(name)")
            return false
        }
        return true
    }

    @Test func unpacksDebiansGNUSparseArchiveToTheSameDisk() async throws {
        try await expectUnpacked(
            GuestImage(
                id: "debian-13", title: "Debian 13",
                url: vendor.appending(path: "debian-13-generic-arm64.tar.xz"),
                checksums: vendor.appending(path: "SHA512SUMS"), digestAlgorithm: .sha512,
                format: .tarXZ(member: "disk.raw")),
            matches: "debian.raw")
    }

    @Test func unpacksUbuntusQCOW2ToTheSameDiskAsQEMU() async throws {
        try await expectUnpacked(
            GuestImage(
                id: "ubuntu-26.04", title: "Ubuntu 26.04",
                url: vendor.appending(path: "ubuntu-26.04-server-cloudimg-arm64.img"),
                checksums: vendor.appending(path: "SHA256SUMS"), digestAlgorithm: .sha256, format: .qcow2,
                signature: .detached(vendor.appending(path: "SHA256SUMS.gpg")), signingKeys: [.ubuntuCloudImages]),
            matches: "ubuntu.raw")
    }

    // Disk images the person names unpack in the unpacker the same as QEMU writes them (ADR-0090).
    @Test(arguments: [
        ("fedora.qcow2", "fedora.raw"), ("alpine.qcow2", "alpine.raw"), ("suse.qcow2", "suse.raw"),
        ("debian.asif", "debian.raw"),
    ])
    func unpacksDiskImagesToTheSameDisk(image: String, reference: String) throws {
        guard has(image), has(reference) else { return }
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-vendor-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let handle = try FileHandle(forReadingFrom: vendor.appending(path: image))
        defer { try? handle.close() }
        let started = ContinuousClock.now
        let info = try ImageUnpacker.unpack(
            handle, into: folder, options: ImageUnpacker.Options(format: nil, limit: .max, check: false),
            diskutil: ASIFImage.diskutil, stop: StopSignal())
        let elapsed = ContinuousClock.now - started
        let unpacked = folder.appending(path: ImageUnpacker.diskName)
        let expected = vendor.appending(path: reference).resolvingSymlinksInPath()
        #expect(try size(of: unpacked) == size(of: expected))
        #expect(try sameContents(unpacked, expected))
        print("\(image): \(info.format), unpacked in \(elapsed), loader \(info.bootLoader ?? "none")")
    }

    func expectUnpacked(_ image: GuestImage, matches reference: String) async throws {
        guard has(image.fileName), has(reference) else { return }
        let cache = ImageCache(
            directory: FileManager.default.temporaryDirectory.appending(
                path: "osmates-vendor-\(UUID().uuidString)", directoryHint: .isDirectory),
            unpacker: .inThisProcess)
        defer { try? FileManager.default.removeItem(at: cache.directory) }

        let started = ContinuousClock.now
        let base = try await cache.baseImage(of: image, limit: .max) { _ in }
        let elapsed = ContinuousClock.now - started

        let expected = vendor.appending(path: reference).resolvingSymlinksInPath()
        #expect(try size(of: base.url) == size(of: expected))
        #expect(try sameContents(base.url, expected))
        var info = stat()
        stat(base.url.path, &info)
        print("\(image.id): unpacked in \(elapsed), \(Int(info.st_blocks) * 512 / (1 << 20)) MiB on disk")
    }

    func size(of url: URL) throws -> UInt64 {
        try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 ?? 0
    }

    func sameContents(_ a: URL, _ b: URL) throws -> Bool {
        let first = try FileHandle(forReadingFrom: a)
        let second = try FileHandle(forReadingFrom: b)
        defer {
            try? first.close()
            try? second.close()
        }
        while true {
            let left = try first.read(upToCount: 8 << 20) ?? Data()
            let right = try second.read(upToCount: 8 << 20) ?? Data()
            guard left == right else { return false }
            if left.isEmpty { return true }
        }
    }
}
