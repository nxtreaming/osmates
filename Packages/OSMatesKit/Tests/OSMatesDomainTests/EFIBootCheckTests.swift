import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// The boot check refuses only a disk on which a new machine's firmware finds no arm64 loader, read as EDK2 reads it
// (ADR-0090). The disks are built in memory.
@Suite(.timeLimit(.minutes(1))) struct EFIBootCheckTests {
    static let diskSize = 34 << 20
    static let start = 2048

    func check(_ disk: Data, reads: ReadCounter? = nil) throws -> String {
        try boot(disk, reads: reads).description
    }

    func boot(_ disk: Data, reads: ReadCounter? = nil) throws -> LinuxBoot {
        try EFIBootCheck.check(size: UInt64(disk.count)) { offset, count in
            reads?.count()
            return disk.subdata(in: Int(offset)..<Int(offset) + count)
        }
    }

    func esp(_ files: [SyntheticDisk.File], kind: SyntheticDisk.FATKind = .fat16, lowercase: Bool = false) -> Data {
        SyntheticDisk.fat(sectors: 32 << 11 - 64, kind: kind, files: files, lowercase: lowercase).bytes
    }

    func gpt(_ volume: Data, type: UUID = PartitionType.efiSystem, size: Int = diskSize, hybrid: Bool = false) -> Data {
        SyntheticDisk.gpt(
            size: size, partitions: [SyntheticDisk.Partition(type: type, start: Self.start, volume: volume)],
            hybrid: hybrid)
    }

    @Test func findsTheLoaderOnAGPTsEFISystemPartition() throws {
        let found = try check(gpt(esp([SyntheticDisk.arm64Loader])))
        #expect(found == "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1 (EFI system)")
    }

    // An import compares the partition at a resume (ADR-0147 point 1).
    @Test func returnsTheLoadersPartition() throws {
        let found = try boot(gpt(esp([SyntheticDisk.arm64Loader])))
        #expect(found.partition == 1)
        #expect(found.firstLBA == UInt64(Self.start))
        #expect(found.sectors == UInt64(32 << 11 - 64))
        #expect(found.partitionGUID != nil)
    }

    @Test(arguments: [SyntheticDisk.FATKind.fat12, .fat32])
    func readsFAT12AndFAT32(kind: SyntheticDisk.FATKind) throws {
        let sectors = kind == .fat12 ? 8 << 11 : 40 << 11
        let volume = SyntheticDisk.fat(sectors: sectors, kind: kind, files: [SyntheticDisk.arm64Loader]).bytes
        #expect(try check(gpt(volume, size: 48 << 20)).hasPrefix("\\EFI\\BOOT\\BOOTAA64.EFI"))
    }

    @Test func takesNamesWithoutRegardToCase() throws {
        #expect(try check(gpt(esp([SyntheticDisk.arm64Loader], lowercase: true))).hasPrefix("\\EFI\\BOOT"))
    }

    @Test func takesAnMBRsEFISystemPartition() throws {
        let disk = SyntheticDisk.mbr(
            size: Self.diskSize, records: [(type: 0xEF, start: Self.start, volume: esp([SyntheticDisk.arm64Loader]))])
        #expect(try check(disk) == "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1")
    }

    @Test func takesAHybridMBR() throws {
        #expect(try check(gpt(esp([SyntheticDisk.arm64Loader]), hybrid: true)).hasSuffix("(EFI system)"))
    }

    // EDK2's boot manager tries the removable-media path on each file system, whatever its partition's type.
    @Test func findsTheLoaderOnAPartitionOfAnyType() throws {
        let disk = gpt(esp([SyntheticDisk.arm64Loader]), type: PartitionType.linuxFilesystem)
        #expect(try check(disk) == "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1 (Linux file system)")
    }

    @Test func followsTheEBRChainToALogicalPartition() throws {
        let other = SyntheticDisk.fat(sectors: 4 << 11, kind: .fat12, files: []).bytes
        let disk = SyntheticDisk.mbr(
            size: 48 << 20, records: [], logical: [other, esp([SyntheticDisk.arm64Loader])], extendedStart: Self.start)
        #expect(try check(disk) == "\\EFI\\BOOT\\BOOTAA64.EFI on logical partition 6")
    }

    @Test func readsAFATVolumeAtSectorZero() throws {
        let volume = SyntheticDisk.fat(sectors: Self.diskSize / 512, kind: .fat16, files: [SyntheticDisk.arm64Loader])
        #expect(try check(volume.bytes) == "\\EFI\\BOOT\\BOOTAA64.EFI on the disk's FAT volume")
    }

    @Test func namesAnX86Image() {
        #expect(throws: DiskImageProblem.x86Only) { try check(gpt(esp([SyntheticDisk.x86Loader]))) }
    }

    @Test func namesAnImageThatStartsOnlyFromABootEntry() {
        let disk = gpt(esp([SyntheticDisk.File("EFI/debian/grubaa64.efi", SyntheticDisk.program(machine: 0xAA64))]))
        #expect(throws: DiskImageProblem.bootEntryOnly(["DEBIAN"], more: 0)) { try check(disk) }
    }

    // What the refusal carries stays small however many folders \EFI holds.
    @Test func namesTheFirstBootEntryFoldersAndCountsTheRest() {
        let loader = SyntheticDisk.program(machine: 0xAA64)
        let folders = (0..<20).map { SyntheticDisk.File("EFI/D\($0)/grubaa64.efi", loader) }
        #expect(throws: DiskImageProblem.bootEntryOnly((0..<8).map { "D\($0)" }, more: 12)) {
            try check(gpt(esp(folders)))
        }
    }

    @Test func namesALoaderForAnotherMachine() {
        let disk = gpt(esp([SyntheticDisk.File("EFI/BOOT/BOOTAA64.EFI", SyntheticDisk.program(machine: 0x8664))]))
        #expect(throws: DiskImageProblem.loaderForMachine(0x8664)) { try check(disk) }
    }

    @Test func refusesAGPTForSectorsOf4096Bytes() {
        var disk = gpt(esp([SyntheticDisk.arm64Loader]))
        let header = disk.subdata(in: 512..<1024)
        disk.replaceSubrange(512..<1024, with: Data(count: 512))
        disk.replaceSubrange(4096..<4608, with: header)
        #expect(throws: DiskImageProblem.gptFor4096ByteSectors) { try check(disk) }
    }

    // EDK2 drops an entry outside the usable blocks, overlapping ones and those with attribute bit 1, and keeps the rest.
    @Test func keepsTheEntriesTheFirmwareKeeps() throws {
        let small = { (files: [SyntheticDisk.File]) in
            SyntheticDisk.fat(sectors: 8 << 11, kind: .fat12, files: files).bytes
        }
        let loader = [SyntheticDisk.arm64Loader]
        let disk = SyntheticDisk.gpt(
            size: Self.diskSize,
            partitions: [
                SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 2048, volume: small(loader)),
                SyntheticDisk.Partition(type: PartitionType.linuxFilesystem, start: 4096, volume: small([])),
                SyntheticDisk.Partition(type: PartitionType.linuxFilesystem, start: 60_000, volume: Data()),
                SyntheticDisk.Partition(
                    type: PartitionType.efiSystem, start: 30_720, volume: small(loader), attributes: 0b10),
                SyntheticDisk.Partition(type: PartitionType.basicData, start: 49_152, volume: small(loader)),
            ])
        #expect(try check(disk) == "\\EFI\\BOOT\\BOOTAA64.EFI on partition 5 (Microsoft basic data)")
    }

    // A header EDK2 takes does not have to place its usable blocks or its backup inside the image.
    @Test func takesAHeaderWhoseBackupLiesPastTheImage() throws {
        var disk = gpt(esp([SyntheticDisk.arm64Loader]))
        Self.patchHeader(&disk) { header in
            header.replaceSubrange(32..<40, with: Self.le64(1 << 40))
            header.replaceSubrange(48..<56, with: Self.le64(1 << 39))
        }
        #expect(try check(disk).hasSuffix("(EFI system)"))
    }

    // Without a record of type 0xEE at LBA 1 a GPT header is left alone, as stale ones over an MBR are.
    @Test func readsTheMBRUnderAStaleGPTHeader() throws {
        var disk = SyntheticDisk.mbr(
            size: Self.diskSize, records: [(type: 0xEF, start: Self.start, volume: esp([SyntheticDisk.arm64Loader]))])
        disk.replaceSubrange(512..<520, with: Data("EFI PART".utf8))
        #expect(try check(disk) == "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1")
    }

    static func le64(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    // Changes the primary header and gives it its checksum again.
    static func patchHeader(_ disk: inout Data, _ change: (inout [UInt8]) -> Void) {
        var header = [UInt8](disk.subdata(in: 512..<604))
        change(&header)
        header.replaceSubrange(16..<20, with: [0, 0, 0, 0])
        let checksum = CRC32.checksum(header)
        header.replaceSubrange(16..<20, with: (0..<4).map { UInt8(truncatingIfNeeded: checksum >> (8 * $0)) })
        disk.replaceSubrange(512..<604, with: header)
    }

    @Test func refusesADamagedPrimaryGPT() throws {
        var disk = gpt(esp([SyntheticDisk.arm64Loader]))
        disk[512 + 16] ^= 0xFF
        #expect {
            try check(disk)
        } throws: { error in
            if case DiskImageProblem.damagedPrimaryGPT = error { true } else { false }
        }
    }

    @Test func namesADiskWithoutAFATVolume() {
        let disk = gpt(Data(repeating: 0, count: 1 << 20), type: PartitionType.linuxFilesystem)
        #expect(throws: DiskImageProblem.noFATVolume) { try check(disk) }
        #expect(throws: DiskImageProblem.noPartitionTable) { try check(Data(count: 4 << 20)) }
    }

    @Test func endsALoopingEBRChain() {
        let reads = ReadCounter()
        let disk = SyntheticDisk.loopingEBR(size: Self.diskSize, extendedStart: Self.start)
        #expect(throws: DiskImageProblem.noPartitionTable) { try check(disk, reads: reads) }
        #expect(reads.value <= EFIBootCheck.maximumLinks + 4)
    }

    // A chain is read a cluster at a time, as far as what is read needs: a looping root directory ends at the
    // directory bound, long before as many steps as the volume has clusters.
    @Test func endsALoopingDirectoryAtItsBound() {
        // 512-byte clusters, and a root of 32 entries that fills two of them, the second pointing back at the first.
        var volume = SyntheticDisk.fat(
            sectors: 40 << 11, kind: .fat32, files: [SyntheticDisk.arm64Loader], extraEntries: 31)
        let root = volume.clusters[""] ?? 0
        let next = volume.bytes.subdata(in: volume.fatOffset + Int(root) * 4..<volume.fatOffset + Int(root) * 4 + 4)
        volume.setEntry(next.enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * $1.offset) }, to: root)
        let reads = ReadCounter()
        #expect {
            try check(gpt(volume.bytes, size: 48 << 20), reads: reads)
        } throws: { error in
            if case DiskImageProblem.damagedFATVolume(let reason) = error { reason.contains("65536") } else { false }
        }
        #expect(reads.value <= 2 * (EFIBootCheck.maximumDirectoryEntries * 32 / 512) + 16, "\(reads.value) reads")
    }

    @Test func endsADirectoryOfTooManyEntries() {
        let volume = SyntheticDisk.fat(
            sectors: 40 << 11, kind: .fat32, files: [SyntheticDisk.arm64Loader], extraEntries: 70_000)
        #expect {
            try check(gpt(volume.bytes, size: 48 << 20))
        } throws: { error in
            if case DiskImageProblem.damagedFATVolume(let reason) = error { reason.contains("65536") } else { false }
        }
    }

    @Test(arguments: [(16, UInt8(3)), (13, 3)])
    func refusesABootSectorOutsideTheSpecification(offset: Int, value: UInt8) {
        var volume = esp([SyntheticDisk.arm64Loader])
        volume[offset] = value
        #expect {
            try check(gpt(volume))
        } throws: { error in
            if case DiskImageProblem.damagedFATVolume = error { true } else { false }
        }
    }

    // EDK2's FAT driver does not mount these, so the firmware would never see the loader on them.
    @Test(arguments: [(40, UInt8(0x80)), (42, 1), (21, 0xF7)])
    func refusesAFAT32VolumeTheFirmwareDoesNotMount(offset: Int, value: UInt8) {
        var volume = SyntheticDisk.fat(sectors: 40 << 11, kind: .fat32, files: [SyntheticDisk.arm64Loader]).bytes
        volume[offset] = value
        #expect {
            try check(gpt(volume, size: 48 << 20))
        } throws: { error in
            if case DiskImageProblem.damagedFATVolume(let reason) = error {
                reason.contains("does not mount")
            } else {
                false
            }
        }
    }

    @Test func refusesRegionsPastThePartition() {
        var volume = esp([SyntheticDisk.arm64Loader])
        // A total sector count larger than the partition.
        volume[19] = 0
        volume[20] = 0
        volume.replaceSubrange(32..<36, with: [0x00, 0x00, 0x10, 0x00])
        #expect {
            try check(gpt(volume))
        } throws: { error in
            if case DiskImageProblem.damagedFATVolume = error { true } else { false }
        }
    }
}

final class ReadCounter: @unchecked Sendable {
    // Unchecked: the check reads on the test's thread only.
    private(set) var value = 0

    func count() {
        value += 1
    }
}
