import DiskImageKit
import Foundation
import OSMatesDomain
import Testing
import Virtualization

@testable import OSMatesVirtualization

// The disk format measurement's ASIF image takes the root disk's place, attached as every disk is; the seed and the
// bundle's disk stay as they were (ADR-0124).
@Suite struct VirtualMachineRootDiskImageTests {
    let folder: URL
    let root: URL
    let seed: URL
    let asif: URL

    init() throws {
        folder = try VirtualMachineConfigurationBuilderTests.folder()
        root = folder.appending(path: "disk.img")
        seed = folder.appending(path: "seed.img")
        asif = folder.appending(path: "measure.asif")
        for file in [root, seed] {
            FileManager.default.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 64 << 20)
            try handle.close()
        }
        _ = try DiskImage(creating: .asif(url: asif, blockCount: (64 << 20) / 512, blockSize: .bytes512))
    }

    var spec: VirtualMachineSpec {
        var spec = VirtualMachineConfigurationBuilderTests.linuxSpec()
        spec.guestSystem = .linux
        spec.disks = [DiskSpec(image: root), DiskSpec(image: seed, readOnly: true)]
        return spec
    }

    func attachments(rootDiskImage: URL?) throws -> [VZDiskImageStorageDeviceAttachment] {
        try VirtualMachineConfigurationBuilder().assemble(
            for: spec, networkAttachment: nil, rootDiskImage: rootDiskImage
        ).storageDevices.map { try #require($0.attachment as? VZDiskImageStorageDeviceAttachment) }
    }

    @Test func anASIFImageTakesTheRootDisksPlace() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let disks = try attachments(rootDiskImage: asif)

        #expect(disks.map(\.url) == [asif, seed])
        let first = try #require(disks.first)
        #expect(!first.isReadOnly && first.cachingMode == .cached && first.synchronizationMode == .full)
        #expect(disks.last?.isReadOnly == true && disks.last?.cachingMode == .cached)
    }

    @Test func withoutOneTheBundlesDiskIsAttached() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let disks = try attachments(rootDiskImage: nil)

        #expect(disks.map(\.url) == [root, seed])
        #expect(disks.first?.cachingMode == .cached && disks.first?.synchronizationMode == .full)
    }

    @Test func anImageThatCannotOpenNamesItself() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let missing = folder.appending(path: "missing.asif")

        #expect {
            _ = try attachments(rootDiskImage: missing)
        } throws: { error in
            guard case VirtualizationError.diskUnavailable(let path, _) = error else { return false }
            return path == missing.path
        }
    }
}
