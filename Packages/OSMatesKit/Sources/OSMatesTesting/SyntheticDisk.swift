import Foundation
import OSMatesDomain

// Small disks built in memory for the boot check and the unpacker: GPT or MBR tables and FAT12, FAT16 or FAT32
// volumes laid out by Microsoft's FAT specification, holding the files a test names (ADR-0090).
public enum SyntheticDisk {
    public static let sector = 512

    public enum FATKind: Sendable {
        case fat12, fat16, fat32
    }

    public struct File: Sendable {
        public var path: [String]
        public var contents: Data

        public init(_ path: String, _ contents: Data) {
            self.path = path.split(separator: "/").map(String.init)
            self.contents = contents
        }
    }

    // A volume and where its first FAT and each path's first cluster are.
    public struct FATVolume: Sendable {
        public var bytes: Data
        public var fatOffset: Int
        public var kind: FATKind
        public var clusters: [String: UInt32]

        // Points `cluster`'s FAT entry at `next`.
        public mutating func setEntry(_ cluster: UInt32, to next: UInt32) {
            let index = Int(cluster)
            switch kind {
            case .fat12:
                let at = fatOffset + index + index / 2
                var pair = UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
                pair =
                    index % 2 == 0
                    ? (pair & 0xF000) | UInt16(next & 0xFFF) : (pair & 0x000F) | UInt16(next & 0xFFF) << 4
                bytes[at] = UInt8(pair & 0xFF)
                bytes[at + 1] = UInt8(pair >> 8)
            case .fat16:
                put(&bytes, UInt16(next), at: fatOffset + index * 2)
            case .fat32:
                put(&bytes, next, at: fatOffset + index * 4)
            }
        }
    }

    // A program's first bytes: an MZ header whose e_lfanew points at a PE header for `machine`.
    public static func program(machine: UInt16, size: Int = 1024) -> Data {
        var bytes = Data(count: size)
        bytes[0] = UInt8(ascii: "M")
        bytes[1] = UInt8(ascii: "Z")
        put(&bytes, UInt32(0x80), at: 0x3C)
        bytes.replaceSubrange(0x80..<0x84, with: [0x50, 0x45, 0, 0])
        put(&bytes, machine, at: 0x84)
        return bytes
    }

    public static let arm64Loader = File("EFI/BOOT/BOOTAA64.EFI", program(machine: 0xAA64))
    public static let x86Loader = File("EFI/BOOT/BOOTX64.EFI", program(machine: 0x8664))

    // `extraEntries` adds that many empty files to the root directory. `longNames` writes each name that is not an
    // upper-case 8.3 name as long-name entries before a short name, as Windows does (ADR-0117).
    public static func fat(
        sectors: Int, kind: FATKind, files: [File], lowercase: Bool = false, extraEntries: Int = 0,
        fats: Int = 2, sectorsPerCluster requested: Int? = nil, longNames: Bool = false
    ) -> FATVolume {
        let sectorsPerCluster =
            requested
            ?? {
                switch kind {
                case .fat12: return 8
                case .fat16: return 4
                case .fat32: return 1
                }
            }()
        let reserved = kind == .fat32 ? 32 : 1
        let rootEntries = kind == .fat32 ? 0 : 512
        let rootSectors = rootEntries * 32 / sector
        let bits = kind == .fat12 ? 12 : kind == .fat16 ? 16 : 32
        var fatSectors = 1
        while true {
            let clusters = (sectors - reserved - rootSectors - fats * fatSectors) / sectorsPerCluster
            let needed = ((clusters + 2) * bits + 8 * sector - 1) / (8 * sector)
            if needed <= fatSectors { break }
            fatSectors = needed
        }
        let clusterBytes = sectorsPerCluster * sector
        var bytes = Data(count: sectors * sector)
        bytes[0] = 0xEB
        bytes[1] = kind == .fat32 ? 0x58 : 0x3C
        bytes[2] = 0x90
        bytes.replaceSubrange(3..<11, with: Data("MSWIN4.1".utf8))
        put(&bytes, UInt16(sector), at: 11)
        bytes[13] = UInt8(sectorsPerCluster)
        put(&bytes, UInt16(reserved), at: 14)
        bytes[16] = UInt8(fats)
        put(&bytes, UInt16(rootEntries), at: 17)
        if sectors < 0x10000, kind != .fat32 {
            put(&bytes, UInt16(sectors), at: 19)
        } else {
            put(&bytes, UInt32(sectors), at: 32)
        }
        bytes[21] = 0xF8
        if kind == .fat32 {
            put(&bytes, UInt32(fatSectors), at: 36)
            put(&bytes, UInt32(2), at: 44)
            bytes.replaceSubrange(82..<90, with: Data("FAT32   ".utf8))
        } else {
            put(&bytes, UInt16(fatSectors), at: 22)
            bytes.replaceSubrange(54..<62, with: Data((kind == .fat12 ? "FAT12   " : "FAT16   ").utf8))
        }
        bytes[510] = 0x55
        bytes[511] = 0xAA
        var volume = FATVolume(bytes: bytes, fatOffset: reserved * sector, kind: kind, clusters: [:])
        let end: UInt32 = kind == .fat12 ? 0xFFF : kind == .fat16 ? 0xFFFF : 0x0FFF_FFFF
        volume.setEntry(0, to: end & 0xFFFF_FFF8)
        volume.setEntry(1, to: end)
        let dataStart = (reserved + fats * fatSectors + rootSectors) * sector
        var next: UInt32 = 2
        func allocate(_ count: Int) -> UInt32 {
            let first = next
            for index in 0..<max(count, 1) {
                let cluster = first + UInt32(index)
                volume.setEntry(cluster, to: index == max(count, 1) - 1 ? end : cluster + 1)
            }
            next += UInt32(max(count, 1))
            return first
        }
        func write(_ data: Data, from cluster: UInt32) {
            let offset = dataStart + Int(cluster - 2) * clusterBytes
            volume.bytes.replaceSubrange(offset..<offset + data.count, with: data)
        }
        func entry(_ name: String, attributes: UInt8, cluster: UInt32, size: Int) -> Data {
            var entry = Data(repeating: 0x20, count: 11)
            let parts = name.hasPrefix(".") ? [name] : name.split(separator: ".", maxSplits: 1).map(String.init)
            let base = Array((lowercase ? parts[0].lowercased() : parts[0].uppercased()).utf8.prefix(8))
            entry.replaceSubrange(0..<base.count, with: base)
            if parts.count == 2 {
                let suffix = Array((lowercase ? parts[1].lowercased() : parts[1].uppercased()).utf8.prefix(3))
                entry.replaceSubrange(8..<8 + suffix.count, with: suffix)
            }
            if longNames, let short = shortName(of: name) {
                entry = Data(short)
            }
            entry.append(Data(count: 21))
            entry[11] = attributes
            put(&entry, UInt16(cluster >> 16), at: 20)
            put(&entry, UInt16(cluster & 0xFFFF), at: 26)
            put(&entry, UInt32(size), at: 28)
            return entry
        }
        // Each directory's entries, by path; the root's is "".
        var directories: [String: Data] = ["": Data()]
        var order = [""]
        for file in files {
            for depth in 1..<file.path.count {
                let path = file.path[0..<depth].joined(separator: "/")
                if directories[path] == nil {
                    directories[path] = Data()
                    order.append(path)
                }
            }
        }
        // Long names written before their short entries.
        func entries(_ name: String, attributes: UInt8, cluster: UInt32, size: Int) -> Data {
            let short = entry(name, attributes: attributes, cluster: cluster, size: size)
            guard longNames, shortName(of: name) != nil else { return short }
            return longNameEntries(name, checksum: longNameChecksum([UInt8](short.prefix(11)))) + short
        }
        func entryCount(of path: String) -> Int {
            let children =
                files.filter { $0.path.dropLast().joined(separator: "/") == path }.map { $0.path.last ?? "" }
                + order.dropFirst().filter {
                    $0.split(separator: "/").dropLast().joined(separator: "/") == path
                }.map { String($0.split(separator: "/").last ?? "") }
            return 2 + children.reduce(0) { count, name in count + 1 + (longNames ? longNameCount(name) : 0) }
        }
        let rootCluster: UInt32? = kind == .fat32 ? allocate(1) : nil
        for path in order.dropFirst() {
            volume.clusters[path] = allocate(max(1, (entryCount(of: path) * 32 + clusterBytes - 1) / clusterBytes))
        }
        for file in files {
            let cluster = allocate((file.contents.count + clusterBytes - 1) / clusterBytes)
            let path = file.path.joined(separator: "/")
            volume.clusters[path] = cluster
            write(file.contents, from: cluster)
            let parent = file.path.dropLast().joined(separator: "/")
            directories[parent]?.append(
                entries(file.path.last ?? "", attributes: 0x20, cluster: cluster, size: file.contents.count))
        }
        for path in order.dropFirst() {
            let components = path.split(separator: "/").map(String.init)
            let parent = components.dropLast().joined(separator: "/")
            let cluster = volume.clusters[path] ?? 0
            directories[parent]?.append(entries(components.last ?? "", attributes: 0x10, cluster: cluster, size: 0))
            let dot = entry(".", attributes: 0x10, cluster: cluster, size: 0)
            let dotdot = entry("..", attributes: 0x10, cluster: volume.clusters[parent] ?? 0, size: 0)
            directories[path] = dot + dotdot + (directories[path] ?? Data())
        }
        for index in 0..<extraEntries {
            directories[""]?.append(entry(String(format: "F%07d.TXT", index), attributes: 0x20, cluster: 0, size: 0))
        }
        for path in order.dropFirst() {
            write(directories[path] ?? Data(), from: volume.clusters[path] ?? 2)
        }
        let root = directories[""] ?? Data()
        if let rootCluster {
            let count = max(1, (root.count + clusterBytes - 1) / clusterBytes)
            volume.clusters[""] = rootCluster
            write(root.prefix(clusterBytes), from: rootCluster)
            if count > 1 {
                let rest = allocate(count - 1)
                volume.setEntry(rootCluster, to: rest)
                write(root.dropFirst(clusterBytes), from: rest)
            }
        } else {
            let start = (reserved + fats * fatSectors) * sector
            let length = min(root.count, rootEntries * 32)
            volume.bytes.replaceSubrange(start..<start + length, with: root.prefix(length))
        }
        return volume
    }

    // The short name Windows gives a name that is not an upper-case 8.3 name, nil for one that is: its upper-case 8.3
    // form, or the first six letters of its base and ~1.
    static func shortName(of name: String) -> [UInt8]? {
        guard name != ".", name != ".." else { return nil }
        let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
        let base = parts[0]
        let suffix = parts.count == 2 ? parts[1] : ""
        let valid = { (text: String) in text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }
        if name == name.uppercased(), base.count <= 8, suffix.count <= 3, valid(base), valid(suffix) { return nil }
        var short: [UInt8]
        if base.count <= 8, suffix.count <= 3, valid(base), valid(suffix) {
            short = Array(base.uppercased().utf8)
        } else {
            short =
                Array(base.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.utf8.prefix(6))
                + Array("~1".utf8)
        }
        short += [UInt8](repeating: 0x20, count: 8 - short.count)
        let extensionBytes = Array(suffix.uppercased().utf8.prefix(3))
        return short + extensionBytes + [UInt8](repeating: 0x20, count: 3 - extensionBytes.count)
    }

    static func longNameCount(_ name: String) -> Int {
        guard shortName(of: name) != nil else { return 0 }
        return (name.utf16.count + 12) / 13
    }

    // Microsoft's FAT specification's checksum of an 11-byte short name.
    public static func longNameChecksum(_ short: [UInt8]) -> UInt8 {
        short.prefix(11).reduce(UInt8(0)) { ((($0 & 1) << 7) &+ ($0 >> 1)) &+ $1 }
    }

    // The long-name entries of `name`, last part first, each of 13 UTF-16 units.
    public static func longNameEntries(_ name: String, checksum: UInt8, ordinalMask: UInt8 = 0) -> Data {
        var units = Array(name.utf16)
        let count = (units.count + 12) / 13
        if units.count % 13 != 0 {
            units.append(0)
        }
        units += [UInt16](repeating: 0xFFFF, count: count * 13 - units.count)
        let offsets = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30]
        var data = Data()
        for ordinal in stride(from: count, through: 1, by: -1) {
            var entry = Data(count: 32)
            entry[0] = UInt8(ordinal) | (ordinal == count ? 0x40 : 0) | ordinalMask
            entry[11] = 0x0F
            entry[13] = checksum
            for (index, offset) in offsets.enumerated() {
                let unit = units[(ordinal - 1) * 13 + index]
                entry[offset] = UInt8(unit & 0xFF)
                entry[offset + 1] = UInt8(unit >> 8)
            }
            data.append(entry)
        }
        return data
    }

    // A Windows 11 EFI system partition as Windows writes it: \EFI\Microsoft\Boot\bootmgfw.efi under long names, and the
    // removable-media loader beside it unless `removable` is false.
    public static func windowsESP(machine: UInt16 = 0xAA64, removable: Bool = true, sectors: Int = 2048) -> Data {
        var files = [File("EFI/Microsoft/Boot/bootmgfw.efi", program(machine: machine))]
        if removable {
            files.append(File("EFI/Boot/BOOTAA64.EFI", program(machine: machine)))
        }
        return fat(sectors: sectors, kind: .fat12, files: files, sectorsPerCluster: 1, longNames: true).bytes
    }

    // A volume whose first sector says BitLocker: '-FVE-FS-' at offset 3.
    public static func bitLockerVolume(sectors: Int = 64) -> Data {
        var volume = Data(count: sectors * sector)
        volume.replaceSubrange(0..<3, with: [0xEB, 0x58, 0x90])
        volume.replaceSubrange(3..<11, with: Data("-FVE-FS-".utf8))
        volume[510] = 0x55
        volume[511] = 0xAA
        return volume
    }

    // A disk Windows 11 for Arm starts from: its EFI system partition, Microsoft's reserved partition, the Windows
    // volume, BitLocker's or an NTFS-like one, and its recovery partition, in that order (ADR-0117).
    public static func windowsDisk(
        size: Int = 4 << 20, machine: UInt16 = 0xAA64, bitLocker: Bool = true, removable: Bool = true
    ) -> Data {
        var windows = bitLocker ? bitLockerVolume() : Data(count: 64 * sector)
        if !bitLocker {
            windows.replaceSubrange(3..<11, with: Data("NTFS    ".utf8))
        }
        return gpt(
            size: size,
            partitions: [
                Partition(
                    type: PartitionType.efiSystem, start: 64, volume: windowsESP(machine: machine, removable: removable)
                ),
                Partition(type: PartitionType.microsoftReserved, start: 2112, volume: Data(count: 64 * sector)),
                Partition(type: PartitionType.basicData, start: 2176, volume: windows),
                Partition(type: PartitionType.windowsRecovery, start: 2240, volume: Data(count: 64 * sector)),
            ])
    }

    // An arm64 Linux disk: an EFI system partition with the removable-media loader, `loader` when given, or,
    // `removable` false, with only its distribution's folder, which a boot entry names, and a Linux file system
    // (ADR-0090, ADR-0147). An x86_64 one has BOOTX64.EFI alone.
    public static func linuxDisk(
        size: Int = 4 << 20, removable: Bool = true, x86: Bool = false, loader: Data? = nil
    ) -> Data {
        let removableLoader = loader.map { File("EFI/BOOT/BOOTAA64.EFI", $0) } ?? arm64Loader
        let files =
            x86
            ? [x86Loader]
            : removable
                ? [removableLoader, File("EFI/debian/grubaa64.efi", program(machine: 0xAA64))]
                : [File("EFI/debian/grubaa64.efi", program(machine: 0xAA64))]
        let esp = fat(sectors: 2048, kind: .fat12, files: files, sectorsPerCluster: 1).bytes
        return gpt(
            size: size,
            partitions: [
                Partition(type: PartitionType.efiSystem, start: 64, volume: esp),
                Partition(type: PartitionType.linuxFilesystem, start: 2112, volume: Data(count: 64 * sector)),
            ])
    }

    // A macOS disk as Virtualization.framework installs it: Apple_APFS_ISC, Apple_APFS and Apple_APFS_Recovery, whose
    // containers are not read (ADR-0147 point 1).
    public static func macOSDisk(size: Int = 4 << 20, isc: Bool = true) -> Data {
        var partitions = [
            Partition(type: PartitionType.appleAPFS, start: 2112, volume: Data(count: 2048 * sector)),
            Partition(type: PartitionType.appleAPFSRecovery, start: 4160, volume: Data(count: 512 * sector)),
        ]
        if isc {
            partitions.insert(
                Partition(type: PartitionType.appleAPFSISC, start: 64, volume: Data(count: 1024 * sector)), at: 0)
        }
        return gpt(size: size, partitions: partitions)
    }

    public struct Partition: Sendable {
        public var type: UUID
        public var start: Int
        public var volume: Data
        public var attributes: UInt64

        public init(type: UUID, start: Int, volume: Data, attributes: UInt64 = 0) {
            self.type = type
            self.start = start
            self.volume = volume
            self.attributes = attributes
        }
    }

    // SyntheticGPT's table under a protective MBR, or a hybrid one with an 0x83 record before the 0xEE record, and
    // each partition's volume.
    public static func gpt(size: Int, partitions: [Partition], hybrid: Bool = false) -> Data {
        var disk = Data(count: size)
        let entries = partitions.enumerated().map { index, partition in
            SyntheticGPT.Entry(
                type: partition.type, id: fixedUUID(UInt8(index + 1)), first: UInt64(partition.start),
                last: UInt64(partition.start + partition.volume.count / sector - 1), attributes: partition.attributes)
        }
        for write in SyntheticGPT.writes(diskSize: UInt64(size), entries: entries, diskGUID: fixedUUID(0)) {
            disk.replaceSubrange(Int(write.offset)..<Int(write.offset) + write.bytes.count, with: write.bytes)
        }
        for partition in partitions {
            disk.replaceSubrange(
                partition.start * sector..<partition.start * sector + partition.volume.count, with: partition.volume)
        }
        if hybrid, let first = partitions.first {
            let protective = disk.subdata(in: 446..<462)
            writeRecord(&disk, 0, type: 0x83, start: first.start, sectors: first.volume.count / sector)
            disk.replaceSubrange(462..<478, with: protective)
        }
        return disk
    }

    // An MBR with `records`, each a volume at its first sector, and, when `logical` is not empty, an extended partition
    // at `extendedStart` whose EBR chain holds them, each volume one sector after its EBR.
    public static func mbr(
        size: Int, records: [(type: UInt8, start: Int, volume: Data)], logical: [Data] = [], extendedStart: Int = 0
    ) -> Data {
        var disk = Data(count: size)
        var table: [(UInt8, Int, Int)] = records.map { ($0.type, $0.start, $0.volume.count / sector) }
        for record in records {
            disk.replaceSubrange(
                record.start * sector..<record.start * sector + record.volume.count, with: record.volume)
        }
        if !logical.isEmpty {
            func position(_ index: Int) -> Int {
                extendedStart + logical.prefix(index).reduce(0) { $0 + 1 + $1.count / sector }
            }
            table.append((0x0F, extendedStart, position(logical.count) - extendedStart))
            for (index, volume) in logical.enumerated() {
                let ebr = position(index)
                disk.replaceSubrange((ebr + 1) * sector..<(ebr + 1) * sector + volume.count, with: volume)
                var block = Data(count: sector)
                writeRecord(&block, 0, type: 0x0C, start: 1, sectors: volume.count / sector)
                if index + 1 < logical.count {
                    writeRecord(&block, 1, type: 0x05, start: position(index + 1) - extendedStart, sectors: 1)
                }
                block[510] = 0x55
                block[511] = 0xAA
                disk.replaceSubrange(ebr * sector..<(ebr + 1) * sector, with: block)
            }
        }
        writeMBR(&disk, table)
        return disk
    }

    // A loop: the second EBR names itself as the next.
    public static func loopingEBR(size: Int, extendedStart: Int) -> Data {
        var disk = Data(count: size)
        for at in [extendedStart, extendedStart + 1] {
            var block = Data(count: sector)
            writeRecord(&block, 1, type: 0x05, start: 1, sectors: 1)
            block[510] = 0x55
            block[511] = 0xAA
            disk.replaceSubrange(at * sector..<(at + 1) * sector, with: block)
        }
        writeMBR(&disk, [(0x0F, extendedStart, 128)])
        return disk
    }

    private static func writeMBR(_ disk: inout Data, _ records: [(UInt8, Int, Int)]) {
        for (index, record) in records.prefix(4).enumerated() {
            writeRecord(&disk, index, type: record.0, start: record.1, sectors: record.2)
        }
        disk[510] = 0x55
        disk[511] = 0xAA
    }

    private static func writeRecord(_ block: inout Data, _ index: Int, type: UInt8, start: Int, sectors: Int) {
        let offset = 446 + index * 16
        block[offset + 4] = type
        put(&block, UInt32(start), at: offset + 8)
        put(&block, UInt32(sectors), at: offset + 12)
    }

    // The same disk every time a test builds it.
    public static func fixedUUID(_ seed: UInt8) -> UUID {
        UUID(uuid: (0x05, 0x5A, 0x7E, seed, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, seed))
    }

    static func put<Value: FixedWidthInteger>(_ data: inout Data, _ value: Value, at offset: Int) {
        for index in 0..<MemoryLayout<Value>.size {
            data[data.startIndex + offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
        }
    }
}
