import Darwin
import DiskImageKit
import Foundation
import OSMatesDomain
import Testing

// An ASIF image of a stopped machine's RAW disk that holds its data and nothing more, which the Debug worker's
// TestASIFRootDisks attaches in place of the disk (ADR-0124). `diskutil image create from --format ASIF` writes every
// block of a sparse RAW, holes too, so the data ranges go through the raw device of a blank image attached unmounted.
// DiskImageKit is macOS 27's (ADR-0221).
enum ASIFCopy {
    static let diskutil = URL(filePath: "/usr/sbin/diskutil")
    static let domain = "com.osmates.OSMates.Worker"
    static let key = "TestASIFRootDisks"

    // In the bundle, so that the machine's delete takes it; once the stopped machine's worker has let the disk go.
    @available(macOS 27.0, *)
    static func make(for machine: VirtualMachineID, in bundle: MachineBundle, _ environment: IntegrationEnvironment)
        async throws -> (image: URL, took: Duration)
    {
        try #require(
            try await environment.eventually(timeout: IntegrationEnvironment.workerExitBound) {
                environment.workers(of: machine).isEmpty
            }, "the stopped machine's worker still runs")
        let image = bundle.url.appending(path: "measure.asif")
        return (image, try make(from: bundle.rootDisk, to: image))
    }

    @available(macOS 27.0, *)
    static func make(from raw: URL, to asif: URL) throws -> Duration {
        let started = ContinuousClock.now
        var status = stat()
        guard stat(raw.path, &status) == 0 else { throw POSIXError(.ENOENT) }
        let size = UInt64(status.st_size)
        try? FileManager.default.removeItem(at: asif)
        do {
            let blank = try DiskImage(
                creating: .asif(url: asif, blockCount: Int(size / 512), blockSize: .bytes512))
            try #require(UInt64(blank.size) == size, "the ASIF image is \(blank.size) bytes, the disk \(size)")
        }
        let attached = try IntegrationEnvironment.run(diskutil, ["image", "attach", "--noMount", asif.path])
        // Raw blocks go to this device, so it comes from the Mac's list of attached images, never from printed text.
        let device = try #require(
            try wholeDisk(of: asif), "no attached disk image is \(asif.path); diskutil said \(attached)")
        do {
            let described = try IntegrationEnvironment.run(diskutil, ["info", "-plist", "/dev/\(device)"])
            let info = try PropertyListDecoder().decode(DiskInfo.self, from: Data(described.utf8))
            try #require(info.size == size, "/dev/\(device) holds \(info.size) bytes, the image \(size)")
            try copyData(of: raw, size: size, to: "/dev/r\(device)")
        } catch {
            _ = try? IntegrationEnvironment.run(diskutil, ["eject", "/dev/\(device)"])
            throw error
        }
        // The kernel reads the copied partition table once the device closes.
        Thread.sleep(forTimeInterval: 3)
        let mounted = mountedVolumes(of: device)
        try IntegrationEnvironment.run(diskutil, ["eject", "/dev/\(device)"])
        #expect(mounted.isEmpty, "the Mac mounted the copy's volumes, which changes them: \(mounted)")
        return ContinuousClock.now - started
    }

    struct AttachedImages: Decodable {
        struct Image: Decodable {
            var path: String?
            var entities: [Entity]?
            enum CodingKeys: String, CodingKey {
                case path = "image-path"
                case entities = "system-entities"
            }
        }
        struct Entity: Decodable {
            var device: String?
            enum CodingKeys: String, CodingKey { case device = "dev-entry" }
        }
        var images: [Image]
    }

    struct DiskInfo: Decodable {
        var size: UInt64
        enum CodingKeys: String, CodingKey { case size = "TotalSize" }
    }

    static func wholeDisk(of url: URL) throws -> String? {
        let listed = try PropertyListDecoder().decode(
            AttachedImages.self,
            from: Data(IntegrationEnvironment.run(URL(filePath: "/usr/bin/hdiutil"), ["info", "-plist"]).utf8))
        let image = listed.images.first { $0.path.map { sameFile($0, url.path) } == true }
        return image?.entities?.lazy.compactMap { entity in
            entity.device?.wholeMatch(of: /\/dev\/(disk\d+)/).map { String($0.output.1) }
        }.first
    }

    static func sameFile(_ first: String, _ second: String) -> Bool {
        var one = stat()
        var other = stat()
        return stat(first, &one) == 0 && stat(second, &other) == 0 && one.st_dev == other.st_dev
            && one.st_ino == other.st_ino
    }

    static func copyData(of raw: URL, size: UInt64, to device: String) throws {
        let ranges = try IntegrationEnvironment.dataRanges(of: raw, in: [0..<size])
        let input = open(raw.path, O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(input) }
        let output = open(device, O_WRONLY | O_CLOEXEC)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(output) }
        let chunk = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 4096)
        defer { buffer.deallocate() }
        for range in ranges {
            var offset = range.lowerBound
            while offset < range.upperBound {
                let length = Int(min(UInt64(chunk), range.upperBound - offset))
                guard pread(input, buffer, length, off_t(offset)) == length,
                    pwrite(output, buffer, length, off_t(offset)) == length
                else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                offset += UInt64(length)
            }
        }
        guard fsync(output) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // What `mount` lists on the image's disk or on an APFS container `diskutil list` shows on it.
    static func mountedVolumes(of device: String) -> [String] {
        let listed = (try? IntegrationEnvironment.run(diskutil, ["list", "/dev/\(device)"])) ?? ""
        let disks = Set(listed.matches(of: /disk(\d+)/).map { String($0.output.1) })
        let mounts = (try? IntegrationEnvironment.run(URL(filePath: "/sbin/mount"), [])) ?? ""
        return mounts.split(whereSeparator: \.isNewline).map(String.init).filter { line in
            line.firstMatch(of: /^\/dev\/disk(\d+)/).map { disks.contains(String($0.output.1)) } ?? false
        }
    }

    // The machine's next starts attach `image` in place of its root disk, until `detach`.
    static func attach(_ image: URL, to machine: VirtualMachineID, _ environment: IntegrationEnvironment) throws {
        try environment.run(
            URL(filePath: "/usr/bin/defaults"), "write", domain, key, "-dict-add", machine.description, image.path)
    }

    static func detach(_ environment: IntegrationEnvironment) {
        _ = try? environment.run(URL(filePath: "/usr/bin/defaults"), "delete", domain, key)
    }
}
