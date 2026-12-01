import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// The boot check also reads the whole loader it finds, for its signatures, across clusters and only up to its bound;
// a loader it cannot read whole boots as before (ADR-0167).
@Suite(.timeLimit(.minutes(1))) struct EFIBootLoaderFileTests {
    func loader(_ disk: Data) throws -> (boot: LinuxBoot, file: Data?) {
        try EFIBootCheck.loader(size: UInt64(disk.count)) { offset, count in
            disk.subdata(in: Int(offset)..<Int(offset) + count)
        }
    }

    // A program across many 512-byte clusters, its bytes each different from the cluster before.
    static let program: Data = {
        var program = SyntheticDisk.program(machine: 0xAA64, size: 300 << 10)
        for index in 4096..<program.count {
            program[index] = UInt8(truncatingIfNeeded: index * 7 + index / 512)
        }
        return program
    }()

    @Test func readsTheLoaderAcrossItsClusters() throws {
        let disk = SyntheticDisk.linuxDisk(loader: Self.program)
        let found = try loader(disk)
        #expect(found.file == Self.program)
        #expect(found.boot.description == "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1 (EFI system)")
        #expect(
            try EFIBootCheck.check(size: UInt64(disk.count)) { offset, count in
                disk.subdata(in: Int(offset)..<Int(offset) + count)
            } == found.boot)
    }

    @Test func aReadOutsideTheDiskIsRefusedBeforeTheDiskIsAsked() throws {
        var asked = false
        let reader = DiskReader(size: 1024) { _, count in
            asked = true
            return Data(count: count)
        }
        #expect(throws: DiskImageProblem.self) { try reader.read(1000, 100) }
        #expect(throws: DiskImageProblem.self) { try reader.read(UInt64.max - 10, 100) }
        #expect(!asked)
    }

    @Test func aShortReadIsTruncated() throws {
        let reader = DiskReader(size: 1024) { _, count in Data(count: count / 2) }
        #expect(throws: DiskImageProblem.truncated) { try reader.read(0, 512) }
    }

    @Test func aLoaderOverItsBoundIsNotRead() throws {
        let volume = SyntheticDisk.fat(
            sectors: 2048, kind: .fat12, files: [SyntheticDisk.File("EFI/BOOT/BOOTAA64.EFI", Self.program)],
            sectorsPerCluster: 1)
        let reader = DiskReader(size: UInt64(volume.bytes.count)) { offset, count in
            volume.bytes.subdata(in: Int(offset)..<Int(offset) + count)
        }
        let fat = try #require(
            try FATVolume(
                reader, EFIBootCheck.Volume(start: 0, length: UInt64(volume.bytes.count), name: "", isEFISystem: true)))
        #expect(try fat.removableLoader(largest: Self.program.count) == Self.program)
        #expect(try fat.removableLoader(largest: Self.program.count - 1) == nil)
    }

    @Test func aChainThatEndsEarlyLeavesTheFileUnreadAndTheBootFound() throws {
        var volume = SyntheticDisk.fat(
            sectors: 2048, kind: .fat12, files: [SyntheticDisk.File("EFI/BOOT/BOOTAA64.EFI", Self.program)],
            sectorsPerCluster: 1)
        let first = try #require(volume.clusters["EFI/BOOT/BOOTAA64.EFI"])
        volume.setEntry(first + 20, to: 0xFFF)
        let disk = SyntheticDisk.gpt(
            size: 4 << 20,
            partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 64, volume: volume.bytes)])
        let found = try loader(disk)
        #expect(found.file == nil)
        #expect(found.boot.partition == 1)
    }
}
