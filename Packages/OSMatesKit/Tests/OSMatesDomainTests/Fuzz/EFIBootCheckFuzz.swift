import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// An imported disk's boot check and Linux's: a Windows disk with long names and BitLocker, one without the removable
// loader, one whose long name crosses a cluster, and a Linux disk; their GPT, FAT and directory sectors mutated
// (ADR-0103, ADR-0117).
enum EFIBootCheckFuzz {
    struct Built {
        var disk: [UInt8]
        var regions: [Range<Int>]
    }

    static let espStart = 64 * 512
    static let built: [Built] = {
        let fillers = (0..<13).map { SyntheticDisk.File("EFI/F\($0).TXT", Data([1])) }
        let crossing = SyntheticDisk.gpt(
            size: 4 << 20,
            partitions: [
                SyntheticDisk.Partition(
                    type: PartitionType.efiSystem, start: 64,
                    volume: SyntheticDisk.fat(
                        sectors: 2048, kind: .fat12,
                        files: fillers + [
                            SyntheticDisk.File(
                                "EFI/Microsoft/Boot/bootmgfw.efi", SyntheticDisk.program(machine: 0xAA64))
                        ], sectorsPerCluster: 1, longNames: true
                    ).bytes)
            ])
        let linux = SyntheticDisk.gpt(
            size: 4 << 20,
            partitions: [
                SyntheticDisk.Partition(
                    type: PartitionType.efiSystem, start: 64,
                    volume: SyntheticDisk.fat(
                        sectors: 2048, kind: .fat12, files: [SyntheticDisk.arm64Loader], sectorsPerCluster: 1
                    ).bytes)
            ])
        // The protective MBR and GPT, the ESP's boot sector, FAT and root, its first data clusters, and BitLocker's
        // sector.
        let regions = [
            0..<1024, 1024..<1024 + 512, espStart..<espStart + 512, espStart + 512..<espStart + 4096,
            espStart + 4096..<espStart + 40 * 512, 2176 * 512..<2176 * 512 + 16,
        ]
        return [SyntheticDisk.windowsDisk(), SyntheticDisk.windowsDisk(removable: false), crossing, linux].map {
            Built(disk: [UInt8]($0), regions: regions)
        }
    }()

    static let target = FuzzTarget(
        name: "efi-boot-check", maximumSize: 4096,
        words: [0, 1, 2, 0x0F, 0x40, 0x41, 0xAA64, 0x8664, 0xFFF, 0xFFF8, UInt64(UInt32.max)],
        tokens: ["EFI PART", "MICROS~1", "-FVE-FS-", "MZ", "PE\u{0}\u{0}"].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let made = built[input.choice(built.count)]
        var disk = made.disk
        input.patch(&disk, regions: made.regions)
        let read: EFIBootCheck.Read = { offset, count in
            guard offset <= UInt64(disk.count), UInt64(count) <= UInt64(disk.count) - offset else { return Data() }
            return Data(disk[Int(offset)..<Int(offset) + count])
        }
        if let boot = try? EFIBootCheck.windowsBoot(size: UInt64(disk.count), read: read) {
            guard boot.partition >= 1, boot.firstLBA * 512 < UInt64(disk.count) else {
                fatalError("efi-boot-check: a boot manager outside the disk")
            }
        }
        _ = try? EFIBootCheck.check(size: UInt64(disk.count), read: read)
    }

    static func program(_ index: Int, _ patches: [(Int, Int, [UInt8])]) -> [UInt8] {
        var program = FuzzProgram()
        program.choice(index, of: built.count)
        for (region, offset, bytes) in patches {
            program.patch(region: region, of: built[index].regions.count, offset: offset, bytes)
        }
        return program.bytes
    }

    // Each disk whole; an ordinal of 21; a long name's checksum off.
    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("windows", program(0, [])),
            FuzzSeed("no-removable", program(1, [])),
            FuzzSeed("crossing", program(2, [])),
            FuzzSeed("linux", program(3, [])),
            FuzzSeed("ordinal", program(0, [(4, 0, [0x55])])),
        ]
    }
}
