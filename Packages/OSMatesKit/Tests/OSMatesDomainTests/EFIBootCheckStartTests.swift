import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// A cold start's search of a Linux machine's own disk for any program its firmware starts, by a boot entry or the
// removable path, on disks built in memory (ADR-0204).
@Suite(.timeLimit(.minutes(1))) struct EFIBootCheckStartTests {
    static let diskSize = 48 << 20
    static let start = 2048
    // FAT32 with a sector a cluster needs 65,525 clusters, as mkfs.fat makes an ESP of 1 GiB.
    static let espSectors = 40 << 11

    func holds(_ disk: Data, reads: ReadCounter? = nil) -> Bool? {
        EFIBootCheck.holdsLoader(size: UInt64(disk.count)) { offset, count in
            reads?.count()
            return disk.subdata(in: Int(offset)..<Int(offset) + count)
        }
    }

    func esp(_ files: [SyntheticDisk.File], longNames: Bool = false) -> Data {
        SyntheticDisk.fat(sectors: Self.espSectors, kind: .fat32, files: files, longNames: longNames).bytes
    }

    // An installer's layout: the ESP, then Linux's root file system, which the check does not read past its first
    // sector.
    func disk(esp volume: Data?) -> Data {
        let root = SyntheticDisk.Partition(
            type: PartitionType.linuxFilesystem, start: Self.start + Self.espSectors, volume: Data(count: 1 << 20))
        let partitions =
            volume.map {
                [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: Self.start, volume: $0), root]
            }
            ?? [root]
        return SyntheticDisk.gpt(size: Self.diskSize, partitions: partitions)
    }

    // An installation that stopped after formatting its ESP: no root directory entry, and a data area of zeros.
    @Test func anEmptyESPHoldsNoLoader() {
        let reads = ReadCounter()
        #expect(holds(disk(esp: esp([]))) == false)
        _ = holds(disk(esp: esp([])), reads: reads)
        #expect(reads.value <= 8, "\(reads.value) reads")
    }

    @Test func findsTheRemovableLoader() {
        #expect(holds(disk(esp: esp([SyntheticDisk.arm64Loader]))) == true)
    }

    // An installer's boot entry names its own folder, which may be the only one, under its long name.
    @Test(arguments: [false, true])
    func findsALoaderABootEntryNames(longNames: Bool) {
        let files = [
            SyntheticDisk.File("EFI/ubuntu/shimaa64.efi", SyntheticDisk.program(machine: 0xAA64)),
            SyntheticDisk.File("EFI/ubuntu/grub.cfg", Data("search".utf8)),
        ]
        #expect(holds(disk(esp: esp(files, longNames: longNames))) == true)
    }

    @Test func aFolderWithoutAProgramHoldsNoLoader() {
        let files = [
            SyntheticDisk.File("EFI/ubuntu/grub.cfg", Data("search".utf8)),
            SyntheticDisk.File("EFI/BOOT/empty.efi", Data()),
        ]
        #expect(holds(disk(esp: esp(files))) == false)
    }

    @Test func aDiskWithoutAnESPHoldsNoLoader() {
        #expect(holds(disk(esp: nil)) == false)
    }

    @Test func aDiskNeverWrittenHoldsNoLoader() {
        #expect(holds(Data(count: 4 << 20)) == false)
    }

    // A loader deeper than a folder of \EFI is not read, so the check cannot tell.
    @Test func cannotTellPastTheFoldersItReads() {
        let files = [SyntheticDisk.File("EFI/vendor/arm64/loader.efi", SyntheticDisk.program(machine: 0xAA64))]
        #expect(holds(disk(esp: esp(files))) == nil)
    }

    // The firmware reads the backup of a damaged primary table, which the check does not.
    @Test func cannotTellADamagedTable() {
        var damaged = disk(esp: esp([]))
        damaged[512 + 16] ^= 0xFF
        #expect(holds(damaged) == nil)
    }

    // An ASIF image holds its blocks in its own layout, which the check does not read; a machine's disk is RAW.
    @Test func cannotTellAnASIFImage() {
        var image = Data(count: 4 << 20)
        image.replaceSubrange(0..<4, with: Data("shdw".utf8))
        #expect(holds(image) == nil)
    }

    @Test func cannotTellADiskThatDoesNotRead() {
        let disk = disk(esp: esp([]))
        let holds = EFIBootCheck.holdsLoader(size: UInt64(disk.count)) { offset, count in
            guard offset < 1024 else { throw CocoaError(.fileReadUnknown) }
            return disk.subdata(in: Int(offset)..<Int(offset) + count)
        }
        #expect(holds == nil)
    }
}
