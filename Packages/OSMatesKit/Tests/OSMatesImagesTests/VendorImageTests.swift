import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

/// Unpacks a real vendor archive, when one is provided: set OSMATES_VENDOR_IMAGES to a folder that holds
/// `debian-13-genericcloud-arm64.tar.xz`, Debian's `SHA512SUMS`, and `disk.raw` as `tar` extracts it.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OSMATES_VENDOR_IMAGES"] != nil))
struct VendorImageTests {
    @Test func unpacksDebiansGNUSparseArchiveToTheSameDisk() async throws {
        let vendor = URL(
            filePath: ProcessInfo.processInfo.environment["OSMATES_VENDOR_IMAGES"]!, directoryHint: .isDirectory)
        let cache = ImageCache(
            directory: FileManager.default.temporaryDirectory.appending(
                path: "osmates-vendor-\(UUID().uuidString)", directoryHint: .isDirectory))
        let image = GuestImage(
            id: "debian-13", title: "Debian 13",
            url: vendor.appending(path: "debian-13-genericcloud-arm64.tar.xz"),
            checksums: vendor.appending(path: "SHA512SUMS"), digestAlgorithm: .sha512,
            format: .tarXZ(member: "disk.raw"))

        let started = ContinuousClock.now
        let base = try await cache.baseImage(of: image)
        print("unpacked in \(ContinuousClock.now - started)")

        let reference = vendor.appending(path: "disk.raw").resolvingSymlinksInPath()
        #expect(try size(of: base.url) == size(of: reference))
        #expect(try sameContents(base.url, reference))
        print("cache entry \(base.url.path)")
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
