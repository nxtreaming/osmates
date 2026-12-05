import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// An imported disk's boot check and Linux's: a Windows disk with long names and BitLocker, one without the removable
// loader, one whose long name crosses a cluster, and a Linux disk, all FAT12, their GPT, FAT and directory sectors
// mutated (ADR-0103, ADR-0117); Linux disks on FAT16 and FAT32 as the unpacker checks them, each with regions of its
// own (ADR-0090); the import's whole detection order over each, with a macOS disk and a Linux disk whose loader is
// only under \EFI\debian (ADR-0103 point 7 as ADR-0147 amends it); and a start's search for any loader (ADR-0204).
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
        // The macOS disk's protective MBR, GPT header and partition array.
        let mac = Built(disk: [UInt8](SyntheticDisk.macOSDisk()), regions: [0..<512, 512..<1024, 1024..<1024 + 512])
        return [SyntheticDisk.windowsDisk(), SyntheticDisk.windowsDisk(removable: false), crossing, linux].map {
            Built(disk: [UInt8]($0), regions: regions)
        } + [linuxDisk(.fat16, sectors: 8192), linuxDisk(.fat32, sectors: 67_584), mac]
            + [Built(disk: [UInt8](SyntheticDisk.linuxDisk(removable: false)), regions: regions)]
    }()

    // The smallest FAT32 volume EDK2 types as FAT32 has 65,525 clusters, about 33 MiB at a sector each. Regions: the
    // protective MBR and GPT, the boot sector, the first sectors of the FAT, the root directory and the loader's first
    // cluster.
    static func linuxDisk(_ kind: SyntheticDisk.FATKind, sectors: Int) -> Built {
        let volume = SyntheticDisk.fat(
            sectors: sectors, kind: kind, files: [SyntheticDisk.arm64Loader], sectorsPerCluster: 1)
        let disk = SyntheticDisk.gpt(
            size: (64 + sectors + 64) * 512,
            partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 64, volume: volume.bytes)])
        let bytes = [UInt8](volume.bytes)
        let reserved = Int(bytes[14]) | Int(bytes[15]) << 8
        let fats = Int(bytes[16])
        let rootEntries = Int(bytes[17]) | Int(bytes[18]) << 8
        let fatSectors =
            kind == .fat32
            ? (0..<4).reduce(0) { $0 | Int(bytes[36 + $1]) << ($1 * 8) } : Int(bytes[22]) | Int(bytes[23]) << 8
        let fatStart = reserved * 512
        let rootStart = fatStart + fats * fatSectors * 512
        let dataStart = rootStart + rootEntries * 32
        let cluster = { (path: String) in dataStart + (Int(volume.clusters[path] ?? 2) - 2) * 512 }
        var regions = [
            0..<1024, 1024..<1536, espStart..<espStart + 512, espStart + fatStart..<espStart + fatStart + 2048,
        ]
        if kind == .fat32 {
            regions.append(espStart + cluster("")..<espStart + cluster("") + 512)
        } else {
            regions.append(espStart + rootStart..<espStart + rootStart + 512)
        }
        let loader = espStart + cluster(SyntheticDisk.arm64Loader.path.joined(separator: "/"))
        regions.append(loader..<loader + 512)
        return Built(disk: [UInt8](disk), regions: regions)
    }

    static let target = FuzzTarget(
        name: "efi-boot-check", maximumSize: 4096,
        words: [0, 1, 2, 0x0F, 0x40, 0x41, 0xAA64, 0x8664, 0xFFF, 0xFFF8, UInt64(UInt32.max)],
        tokens: ["EFI PART", "MICROS~1", "-FVE-FS-", "MZ", "PE\u{0}\u{0}", "GRUBAA64EFI", "DEBIAN"].map {
            Array($0.utf8)
        },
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
        _ = EFIBootCheck.holdsLoader(size: UInt64(disk.count), read: read)
        if let found = try? EFIBootCheck.loader(size: UInt64(disk.count), read: read), let file = found.file {
            guard file.count <= EFIBootCheck.largestLoader, file.count <= disk.count else {
                fatalError("efi-boot-check: a loader larger than its bound")
            }
        }
        if let mac = MacOSBootCheck.check(size: UInt64(disk.count), read: read) {
            guard mac.container >= 1, mac.firstLBA * 512 < UInt64(disk.count) else {
                fatalError("efi-boot-check: a macOS container outside the disk")
            }
        }
        do throws(ImportProblem) {
            let boot = try ImportBootCheck.detect(size: UInt64(disk.count), read: read, file: "disk.img")
            if case .linux(let linux) = boot, linux.firstLBA * 512 >= UInt64(disk.count) {
                fatalError("efi-boot-check: a loader's volume outside the disk")
            }
        } catch {
            _ = error.explanation
        }
    }

    static func program(_ index: Int, _ patches: [(Int, Int, [UInt8])]) -> [UInt8] {
        var program = FuzzProgram()
        program.choice(index, of: built.count)
        for (region, offset, bytes) in patches {
            program.patch(region: region, of: built[index].regions.count, offset: offset, bytes)
        }
        return program.bytes
    }

    // Each disk whole; an ordinal of 21; a long name's checksum off; FAT32's root cluster and FAT16's root entries.
    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("windows", program(0, [])),
            FuzzSeed("no-removable", program(1, [])),
            FuzzSeed("crossing", program(2, [])),
            FuzzSeed("linux", program(3, [])),
            FuzzSeed("ordinal", program(0, [(4, 0, [0x55])])),
            FuzzSeed("linux-fat16", program(4, [])),
            FuzzSeed("linux-fat32", program(5, [])),
            FuzzSeed("fat32-root-cluster", program(5, [(2, 44, [0xFF, 0xFF, 0x00, 0x00])])),
            FuzzSeed("fat16-root-entries", program(4, [(2, 17, [0x00, 0x00])])),
            FuzzSeed("macos", program(6, [])),
            FuzzSeed("linux-boot-entry-only", program(7, [])),
        ]
    }
}
