import Foundation

// Whether a new machine's firmware finds an arm64 loader on an untrusted disk image, read as EDK2 reads it (ADR-0090).
public enum EFIBootCheck {
    // Reads `count` bytes at `offset` of the disk, inside it.
    public typealias Read = (_ offset: UInt64, _ count: Int) throws -> Data

    static let maximumLinks = 128
    static let maximumDirectoryEntries = 65_536
    static let loaderHead = 4096
    static let machineArm64: UInt16 = 0xAA64
    // GUIDPartitionTable's bound on the partition array; EDK2 sets none.
    static let largestArray = UInt64(GUIDPartitionTable.maximumEntries * 4096)
    // The boot entry folders a refusal names.
    static let namedFolders = 8

    // The largest loader whose file the check reads for its signatures (ADR-0167).
    public static let largestLoader = 64 << 20
    // The folders of \EFI a start's check reads, one each, as a distribution's installer makes one or two.
    static let searchedFolders = 32

    // Where the firmware finds the loader: its volume, described as "\EFI\BOOT\BOOTAA64.EFI on partition 1 (EFI
    // system)".
    public static func check(size: UInt64, read: @escaping Read) throws -> LinuxBoot {
        try find(size: size, read: read, readsLoader: false).boot
    }

    // The loader as `check` finds it, and its file when it is at most `largestLoader` bytes and its clusters read.
    public static func loader(size: UInt64, read: @escaping Read) throws -> (boot: LinuxBoot, file: Data?) {
        try find(size: size, read: read, readsLoader: true)
    }

    private static func find(size: UInt64, read: @escaping Read, readsLoader: Bool) throws -> (
        boot: LinuxBoot, file: Data?
    ) {
        let reader = DiskReader(size: size, read: read)
        let volumes = try candidates(reader)
        var findings: [Finding] = []
        var damaged: String?
        var foundFAT = false
        for volume in volumes {
            let fat: FATVolume
            do {
                guard let opened = try FATVolume(reader, volume) else { continue }
                fat = opened
            } catch let problem as DiskImageProblem {
                if case .damagedFATVolume(let reason) = problem, damaged == nil {
                    damaged = "\(volume.name): \(reason)"
                }
                continue
            }
            let finding: Finding
            do {
                finding = try fat.search()
            } catch let problem as DiskImageProblem {
                if case .damagedFATVolume(let reason) = problem, damaged == nil {
                    damaged = "\(volume.name): \(reason)"
                }
                continue
            }
            foundFAT = true
            if case .loader(let machine) = finding, machine == machineArm64 {
                let boot = LinuxBoot(
                    partition: volume.entry.map { UInt32($0.index + 1) }, firstLBA: volume.start / 512,
                    sectors: volume.length / 512, partitionGUID: volume.entry?.unique,
                    description: "\\EFI\\BOOT\\BOOTAA64.EFI on \(volume.name)")
                // A loader the walk cannot read whole boots as before; only its signatures go unread.
                return (boot, readsLoader ? try? fat.removableLoader(largest: largestLoader) : nil)
            }
            findings.append(finding)
        }
        for finding in findings {
            if case .loader(machine: let machine) = finding, machine != machineArm64 {
                throw DiskImageProblem.loaderForMachine(machine)
            }
        }
        if findings.contains(where: { if case .notPE = $0 { true } else { false } }) {
            throw DiskImageProblem.malformed("its \\EFI\\BOOT\\BOOTAA64.EFI is not a PE program")
        }
        if findings.contains(.x86Only) { throw DiskImageProblem.x86Only }
        var entries: [String] = []
        for case .bootEntries(let folders) in findings {
            for folder in folders where !entries.contains(folder) {
                entries.append(folder)
            }
        }
        if !entries.isEmpty {
            throw DiskImageProblem.bootEntryOnly(
                Array(entries.prefix(namedFolders)), more: max(0, entries.count - namedFolders))
        }
        if !foundFAT {
            if let damaged { throw DiskImageProblem.damagedFATVolume(damaged) }
            throw DiskImageProblem.noFATVolume
        }
        throw DiskImageProblem.noLoader
    }

    // Whether a machine's own disk gives its firmware a program to start, by a boot entry its installer wrote or by the
    // removable path: true when a FAT volume holds a .efi file in its root, in \EFI or in a folder of \EFI; false when
    // the disk has no partition table and no FAT volume, or no volume holds one. Nil when it cannot tell: an image
    // format's header, a read that fails, a damaged table or volume, or folders deeper than it reads. It reads the
    // tables, each volume's boot sector, and those directories (ADR-0204).
    public static func holdsLoader(size: UInt64, read: @escaping Read) -> Bool? {
        let reader = DiskReader(size: size, read: read)
        do {
            let head = try reader.read(0, Int(min(UInt64(GUIDPartitionTable.headLength), size)))
            guard try DiskImageFormat.identify(head: head, tail: Data()) == nil else { return nil }
        } catch {
            return nil
        }
        let volumes: [Volume]
        do {
            volumes = try candidates(reader)
        } catch DiskImageProblem.noPartitionTable {
            return false
        } catch {
            return nil
        }
        var unsettled = false
        for volume in volumes {
            do {
                guard let fat = try FATVolume(reader, volume) else { continue }
                switch try fat.holdsProgram() {
                case true?: return true
                case false?: continue
                case nil: unsettled = true
                }
            } catch {
                unsettled = true
            }
        }
        return unsettled ? nil : false
    }

    // Where Windows Boot Manager is for machine 0xAA64: the EFI system partition of a valid GPT that holds
    // \EFI\Microsoft\Boot\bootmgfw.efi, names compared without case and read through their long names (ADR-0117).
    public static func windowsBoot(size: UInt64, read: @escaping Read) throws(DiskImageProblem) -> WindowsBoot {
        let reader = DiskReader(size: size, read: read)
        let volumes: [Volume]
        do {
            volumes = try gptVolumes(reader)
        } catch let problem as DiskImageProblem {
            throw problem
        } catch {
            throw .malformed(String(describing: error))
        }
        var found: (volume: Volume, machine: UInt16, fallback: Bool)?
        var other: UInt16?
        for volume in volumes where volume.isEFISystem {
            guard let fat = try? FATVolume(reader, volume),
                let finding = try? fat.windowsBootManager()
            else { continue }
            if finding.machine == machineArm64 {
                found = (volume, finding.machine, finding.hasRemovableLoader)
                break
            }
            other = other ?? finding.machine
        }
        guard let found, let entry = found.volume.entry else {
            if let other { throw .windowsForMachine(other) }
            throw .notWindows
        }
        let bitLocker = volumes.compactMap { volume -> UInt32? in
            guard let entry = volume.entry, entry.type == PartitionType.basicData, volume.length >= 512,
                let sector = try? reader.read(volume.start, 512),
                sector[sector.startIndex + 3..<sector.startIndex + 11]
                    .elementsEqual(Array("-FVE-FS-".utf8))
            else { return nil }
            return UInt32(entry.index + 1)
        }
        return WindowsBoot(
            machine: found.machine, partition: UInt32(entry.index + 1), firstLBA: found.volume.start / 512,
            sectors: found.volume.length / 512, partitionGUID: entry.unique, hasRemovableLoader: found.fallback,
            bitLockerPartitions: bitLocker)
    }

    // A GPT under its protective record, whose header's checksum holds, and its partitions in the table's order.
    private static func gptVolumes(_ reader: DiskReader) throws -> [Volume] {
        let head = try reader.read(0, Int(min(UInt64(GUIDPartitionTable.headLength), reader.size)))
        let bytes = [UInt8](head)
        guard bytes.count >= 1024, bytes[510] == 0x55, bytes[511] == 0xAA else {
            throw DiskImageProblem.noPartitionTable
        }
        let guarded = (0..<4).contains { index in
            bytes[446 + index * 16 + 4] == 0xEE && GUIDPartitionTable.read32(bytes, 446 + index * 16 + 8) == 1
        }
        guard guarded else { throw DiskImageProblem.noPartitionTable }
        do {
            return try gpt(reader, header: Array(bytes[512..<1024]))
        } catch let error as InvalidGPT {
            throw DiskImageProblem.damagedPrimaryGPT(error.reason)
        }
    }

    enum Finding: Hashable {
        case loader(machine: UInt16)
        case notPE
        case x86Only
        case bootEntries([String])
        case nothing
    }

    struct Volume: Hashable {
        var start: UInt64
        var length: UInt64
        var name: String
        var isEFISystem: Bool
        // A GPT entry's place, counted from 0, and its type and unique GUIDs.
        var entry: (index: Int, type: UUID, unique: UUID)?

        static func == (lhs: Volume, rhs: Volume) -> Bool {
            lhs.start == rhs.start && lhs.length == rhs.length && lhs.name == rhs.name
                && lhs.isEFISystem == rhs.isEFISystem && lhs.entry?.index == rhs.entry?.index
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(start)
            hasher.combine(length)
            hasher.combine(entry?.index)
        }
    }

    // EFI system partitions first, then the others in their table's order, then the whole disk. As EDK2's PartitionDxe,
    // a GPT is read only under a record of type 0xEE that starts at LBA 1, hybrid MBRs too, then an El Torito boot
    // catalog, and the MBR's own records only when neither is there.
    static func candidates(_ reader: DiskReader) throws -> [Volume] {
        let head = try reader.read(0, Int(min(UInt64(GUIDPartitionTable.headLength), reader.size)))
        let bytes = [UInt8](head)
        guard bytes.count >= 1024 else { throw DiskImageProblem.noPartitionTable }
        let signature = Array("EFI PART".utf8)
        func signed(at offset: Int) -> Bool {
            bytes.count >= offset + 8 && Array(bytes[offset..<offset + 8]) == signature
        }
        let guarded = (0..<4).contains { index in
            bytes[446 + index * 16 + 4] == 0xEE && GUIDPartitionTable.read32(bytes, 446 + index * 16 + 8) == 1
        }
        var damaged: String?
        if guarded {
            do {
                let volumes = try gpt(reader, header: Array(bytes[512..<1024]))
                return volumes.filter(\.isEFISystem) + volumes.filter { !$0.isEFISystem }
            } catch let error as InvalidGPT {
                damaged = error.reason
            }
        }
        let images = try ElTorito.bootImages(reader)
        guard images.isEmpty else { return images }
        let volumes = try mbr(reader, sector: bytes)
        guard volumes.isEmpty else { return volumes.filter(\.isEFISystem) + volumes.filter { !$0.isEFISystem } }
        if !signed(at: 512), signed(at: 4096) { throw DiskImageProblem.gptFor4096ByteSectors }
        if let damaged { throw DiskImageProblem.damagedPrimaryGPT(damaged) }
        guard FATVolume.claims(Array(bytes.prefix(512))) else { throw DiskImageProblem.noPartitionTable }
        return [Volume(start: 0, length: reader.size, name: "the disk's FAT volume", isEFISystem: false)]
    }

    struct InvalidGPT: Error {
        var reason: String
    }

    // The primary table as EDK2's PartitionValidGptTable takes it, which does not place the usable blocks or the
    // backup inside the disk, and the entries its PartitionCheckGptEntry keeps: used, inside the usable blocks, not
    // overlapping another, and without attribute bit 1, which marks a partition the firmware leaves alone.
    private static func gpt(_ reader: DiskReader, header block: [UInt8]) throws -> [Volume] {
        func invalid(_ reason: String) -> InvalidGPT { InvalidGPT(reason: reason) }
        func read64(_ offset: Int) -> UInt64 { GUIDPartitionTable.read64(block, offset) }
        guard Array(block[0..<8]) == Array("EFI PART".utf8) else { throw invalid("LBA 1 holds no GPT header") }
        let revision = GUIDPartitionTable.read32(block, 8)
        guard revision == 0x0001_0000 else { throw invalid("its revision is 0x\(String(revision, radix: 16))") }
        let size = Int(GUIDPartitionTable.read32(block, 12))
        guard (92...512).contains(size) else { throw invalid("its header says it is \(size) bytes long") }
        var raw = Array(block[0..<size])
        let checksum = GUIDPartitionTable.read32(raw, 16)
        raw.replaceSubrange(16..<20, with: [0, 0, 0, 0])
        guard CRC32.checksum(raw) == checksum else { throw invalid("its header's checksum does not match") }
        guard read64(24) == 1 else { throw invalid("its header names block \(read64(24)) as its own") }
        let count = UInt64(GUIDPartitionTable.read32(block, 80))
        let entrySize = UInt64(GUIDPartitionTable.read32(block, 84))
        guard count > 0 else { throw invalid("it has no partition entries") }
        guard entrySize >= 128, entrySize & (entrySize - 1) == 0 else {
            throw invalid("its partition entries are \(entrySize) bytes long")
        }
        let length = count * entrySize
        guard length <= largestArray else { throw invalid("its partition array is \(length) bytes long") }
        let (start, overflow) = read64(72).multipliedReportingOverflow(by: 512)
        guard !overflow, start <= reader.size, length <= reader.size - start else {
            throw invalid("its partition array lies outside the disk")
        }
        let array = [UInt8](try reader.read(start, Int(length)))
        guard CRC32.checksum(array) == GUIDPartitionTable.read32(block, 88) else {
            throw invalid("its partition array's checksum does not match")
        }
        let firstUsable = read64(40)
        let lastUsable = read64(48)
        var entries:
            [(index: Int, type: UUID, unique: UUID, first: UInt64, last: UInt64, osSpecific: Bool, overlaps: Bool)] =
                []
        for index in 0..<Int(count) {
            let entry = Array(array[index * Int(entrySize)..<index * Int(entrySize) + 128])
            guard entry[0..<16].contains(where: { $0 != 0 }) else { continue }
            let first = GUIDPartitionTable.read64(entry, 32)
            let last = GUIDPartitionTable.read64(entry, 40)
            guard first <= last, first >= firstUsable, last <= lastUsable else { continue }
            let osSpecific = GUIDPartitionTable.read64(entry, 48) & 0b10 != 0
            entries.append(
                (
                    index, GUIDPartitionTable.uuid(entry, 0), GUIDPartitionTable.uuid(entry, 16), first, last,
                    osSpecific, false
                ))
        }
        // Both of two entries in range that overlap are dropped: each is checked against the one before it that ends
        // last. EDK2 also drops an entry that overlaps an out-of-range one after it in the array.
        var holder: Int?
        for position in entries.indices.sorted(by: { entries[$0].first < entries[$1].first }) {
            if let holder, entries[holder].last >= entries[position].first {
                entries[holder].overlaps = true
                entries[position].overlaps = true
            }
            if holder.map({ entries[$0].last < entries[position].last }) ?? true {
                holder = position
            }
        }
        return entries.filter { !$0.osSpecific && !$0.overlaps }.compactMap { entry in
            guard entry.last - entry.first < UInt64.max else { return nil }
            let (start, overflow) = entry.first.multipliedReportingOverflow(by: 512)
            let (length, longer) = (entry.last - entry.first + 1).multipliedReportingOverflow(by: 512)
            guard !overflow, !longer else { return nil }
            return Volume(
                start: start, length: length,
                name: "partition \(entry.index + 1) (\(PartitionType.name(of: entry.type)))",
                isEFISystem: entry.type == PartitionType.efiSystem,
                entry: (entry.index, entry.type, entry.unique))
        }
    }

    // The four records and the logical partitions of an extended one, each inside the disk, none overlapping, as
    // EDK2's PartitionValidMbr takes them.
    private static func mbr(_ reader: DiskReader, sector: [UInt8]) throws -> [Volume] {
        guard sector.count >= 512, sector[510] == 0x55, sector[511] == 0xAA else { return [] }
        let sectors = reader.size / 512
        var primary: [(type: UInt8, start: UInt64, count: UInt64, index: Int)] = []
        for index in 0..<4 {
            let record = Array(sector[446 + index * 16..<446 + (index + 1) * 16])
            let type = record[4]
            let start = UInt64(GUIDPartitionTable.read32(record, 8))
            let count = UInt64(GUIDPartitionTable.read32(record, 12))
            guard type != 0, count != 0 else { continue }
            guard start != 0, start + count <= sectors else { return [] }
            primary.append((type, start, count, index))
        }
        let sorted = primary.sorted { $0.start < $1.start }
        for (before, after) in zip(sorted, sorted.dropFirst()) where after.start < before.start + before.count {
            return []
        }
        var volumes: [Volume] = []
        // A record of type 0xEE guards a GPT, and no file system is read through it.
        for record in primary where record.type != 0xEE {
            if extendedTypes.contains(record.type) {
                volumes += try logical(reader, in: record.start..<record.start + record.count)
            } else {
                volumes.append(
                    Volume(
                        start: record.start * 512, length: record.count * 512, name: "partition \(record.index + 1)",
                        isEFISystem: record.type == 0xEF))
            }
        }
        return volumes
    }

    static let extendedTypes: Set<UInt8> = [0x05, 0x0F, 0x85]

    // Each EBR's first record is a logical partition from the EBR, its second the next EBR from the extended
    // partition's start.
    private static func logical(_ reader: DiskReader, in extended: Range<UInt64>) throws -> [Volume] {
        var volumes: [Volume] = []
        var ebr = extended.lowerBound
        for link in 0..<maximumLinks {
            let block = [UInt8](try reader.read(ebr * 512, 512))
            guard block.count == 512, block[510] == 0x55, block[511] == 0xAA else { break }
            let first = Array(block[446..<462])
            let start = UInt64(GUIDPartitionTable.read32(first, 8))
            let count = UInt64(GUIDPartitionTable.read32(first, 12))
            if first[4] != 0, count != 0, start != 0, ebr + start + count <= extended.upperBound {
                volumes.append(
                    Volume(
                        start: (ebr + start) * 512, length: count * 512, name: "logical partition \(link + 5)",
                        isEFISystem: first[4] == 0xEF))
            }
            let next = Array(block[462..<478])
            let offset = UInt64(GUIDPartitionTable.read32(next, 8))
            guard extendedTypes.contains(next[4]), GUIDPartitionTable.read32(next, 12) != 0, offset != 0,
                extended.lowerBound + offset < extended.upperBound
            else { break }
            ebr = extended.lowerBound + offset
        }
        return volumes
    }
}

// The boot images of an ISO's El Torito catalog, as EDK2's ElTorito.c makes them partitions of a disc copied onto a disk
// of 512-byte blocks, such as Virtualization.framework's USB disk: the entries of the catalog's first 512 bytes that are
// bootable, each from its LBA for its count taken as 2048-byte sectors, or to the volume's end for a count under 2.
enum ElTorito {
    static let sector: UInt64 = 2048
    static let firstDescriptor: UInt64 = 16
    static let entry = 32
    static let entries = 512 / entry

    static func bootImages(_ reader: DiskReader) throws -> [EFIBootCheck.Volume] {
        var volumeSpace: UInt64?
        for index in 0..<UInt64(EFIBootCheck.maximumLinks) {
            let offset = (firstDescriptor + index) * sector
            guard offset + sector <= reader.size else { return [] }
            let descriptor = [UInt8](try reader.read(offset, Int(sector)))
            guard descriptor[0] != 0xFF, Array(descriptor[1..<6]) == Array("CD001".utf8) else { return [] }
            if descriptor[0] == 1 {
                volumeSpace = UInt64(GUIDPartitionTable.read32(descriptor, 80))
            }
            guard descriptor[0] == 0, Array(descriptor[7..<30]) == Array("EL TORITO SPECIFICATION".utf8) else {
                continue
            }
            return try images(reader, catalog: UInt64(GUIDPartitionTable.read32(descriptor, 0x47)), volumeSpace)
        }
        return []
    }

    // A catalog whose validation entry does not sum to 0 holds nothing the firmware starts.
    private static func images(_ reader: DiskReader, catalog: UInt64, _ volumeSpace: UInt64?) throws
        -> [EFIBootCheck.Volume]
    {
        guard catalog > 0, (catalog + 1) * sector <= reader.size else { return [] }
        let bytes = [UInt8](try reader.read(catalog * sector, entries * entry))
        guard bytes[0] == 1, bytes[30] == 0x55, bytes[31] == 0xAA else { return [] }
        let sum = stride(from: 0, to: entry, by: 2).reduce(UInt16(0)) { sum, at in
            sum &+ (UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8)
        }
        guard sum == 0 else { return [] }
        var end = reader.size
        if let volumeSpace, volumeSpace > 0, volumeSpace * sector < end {
            end = volumeSpace * sector
        }
        var images: [EFIBootCheck.Volume] = []
        for index in 1..<entries {
            let at = index * entry
            let lba = UInt64(GUIDPartitionTable.read32(bytes, at + 8))
            let start = lba * sector
            guard bytes[at] == 0x88, lba > 0, start < reader.size else { continue }
            let count = sectors(media: bytes[at + 1], count: UInt64(bytes[at + 6]) | UInt64(bytes[at + 7]) << 8)
            let length =
                count >= 2 ? min(count * sector, reader.size - start) : (end > start ? end : reader.size) - start
            images.append(
                EFIBootCheck.Volume(
                    start: start, length: length, name: "El Torito boot entry \(index)",
                    isEFISystem: true))
        }
        return images
    }

    // A diskette emulation's fixed size, and none for a media type ElTorito.c does not know.
    private static func sectors(media: UInt8, count: UInt64) -> UInt64 {
        switch media {
        case 0, 4: count
        case 1: 0x50 * 0x02 * 0x0F
        case 2: 0x50 * 0x02 * 0x12
        case 3: 0x50 * 0x02 * 0x24
        default: 0
        }
    }
}

// Reads of the disk, refused outside it.
struct DiskReader {
    let size: UInt64
    // Not named `read`: a call `reader.read(offset, count)` would pick the closure over the method and skip its checks.
    private let source: EFIBootCheck.Read

    init(size: UInt64, read: @escaping EFIBootCheck.Read) {
        self.size = size
        self.source = read
    }

    func read(_ offset: UInt64, _ count: Int) throws -> Data {
        let (end, overflow) = offset.addingReportingOverflow(UInt64(count))
        guard !overflow, end <= size else {
            throw DiskImageProblem.malformed("a structure at byte \(offset) lies outside the disk")
        }
        let data = try source(offset, count)
        guard data.count == count else { throw DiskImageProblem.truncated }
        return data
    }
}

// A FAT12, FAT16 or FAT32 volume by Microsoft's FAT specification, as EDK2's FAT driver mounts it, searched for the
// removable-media loader.
struct FATVolume {
    enum Kind {
        case fat12, fat16, fat32
    }

    private let reader: DiskReader
    private let bytesPerSector: UInt64
    private let sectorsPerCluster: UInt64
    private let kind: Kind
    private let fatStart: UInt64
    private let fatBytes: UInt64
    private let rootStart: UInt64
    private let rootEntries: Int
    private let rootCluster: UInt32
    private let dataStart: UInt64
    private let clusterCount: UInt32

    // A boot sector with a jump, the signature and no other file system's name claims to be FAT.
    static func claims(_ sector: [UInt8]) -> Bool {
        guard sector.count >= 512, sector[0] == 0xEB || sector[0] == 0xE9, sector[510] == 0x55, sector[511] == 0xAA
        else { return false }
        let oem = String(decoding: sector[3..<11], as: UTF8.self)
        return oem != "NTFS    " && oem != "EXFAT   "
    }

    // Nil when the volume does not claim to be FAT; a damaged one throws.
    init?(_ reader: DiskReader, _ volume: EFIBootCheck.Volume) throws {
        guard volume.length >= 512 else { return nil }
        let sector = [UInt8](try reader.read(volume.start, 512))
        guard Self.claims(sector) else { return nil }
        func damaged(_ reason: String) -> DiskImageProblem { .damagedFATVolume(reason) }
        let bytesPerSector = UInt64(Self.read16(sector, 11))
        let sectorsPerCluster = UInt64(sector[13])
        let reserved = UInt64(Self.read16(sector, 14))
        let fats = UInt64(sector[16])
        let rootEntries = UInt64(Self.read16(sector, 17))
        let total = Self.read16(sector, 19) != 0 ? UInt64(Self.read16(sector, 19)) : UInt64(Self.read32(sector, 32))
        let fatSectors =
            Self.read16(sector, 22) != 0 ? UInt64(Self.read16(sector, 22)) : UInt64(Self.read32(sector, 36))
        guard [512, 1024, 2048, 4096].contains(bytesPerSector) else {
            throw damaged("its sectors are \(bytesPerSector) bytes")
        }
        guard [1, 2, 4, 8, 16, 32, 64, 128].contains(sectorsPerCluster) else {
            throw damaged("its clusters are \(sectorsPerCluster) sectors")
        }
        guard fats == 1 || fats == 2 else { throw damaged("it has \(fats) FATs") }
        guard reserved >= 1, fatSectors >= 1, total >= 1 else { throw damaged("its regions are empty") }
        let media = sector[21]
        guard media > 0xF7 || [0xF0, 0x00, 0x01].contains(media) else {
            let byte = String(media, radix: 16, uppercase: true)
            throw damaged("its media byte is 0x\(byte), which the firmware does not mount")
        }
        let rootSectors = (rootEntries * 32 + bytesPerSector - 1) / bytesPerSector
        let metadata = reserved + fats * fatSectors + rootSectors
        guard total > metadata, total * bytesPerSector <= volume.length,
            volume.start + total * bytesPerSector <= reader.size
        else { throw damaged("its regions lie outside its partition") }
        let clusters = (total - metadata) / sectorsPerCluster
        guard clusters <= 0x0FFF_FFF5 else { throw damaged("it has \(clusters) clusters") }
        // EDK2 takes a volume without a 16-bit FAT size for FAT32, and its cluster count must agree.
        let kind: Kind
        var rootCluster: UInt32 = 0
        if Self.read16(sector, 22) == 0 {
            kind = .fat32
            guard clusters >= 65525, rootEntries == 0 else { throw damaged("its FAT32 fields disagree") }
            guard Self.read16(sector, 40) & 0x80 == 0 else {
                throw damaged("it is FAT32 with mirroring disabled, which the firmware does not mount")
            }
            let version = Self.read16(sector, 42)
            guard version == 0 else {
                throw damaged("its FAT32 version is \(version), which the firmware does not mount")
            }
            rootCluster = Self.read32(sector, 44)
            guard rootCluster >= 2, UInt64(rootCluster) < clusters + 2 else {
                throw damaged("its root directory starts at cluster \(rootCluster)")
            }
        } else {
            guard clusters < 65525 else { throw damaged("it has \(clusters) clusters and a 16-bit FAT size") }
            kind = clusters < 4085 ? .fat12 : .fat16
            guard rootEntries > 0 else { throw damaged("it has no root directory") }
        }
        let entryBits: UInt64 =
            switch kind {
            case .fat12: 12
            case .fat16: 16
            case .fat32: 32
            }
        guard fatSectors * bytesPerSector * 8 >= (clusters + 2) * entryBits else {
            throw damaged("its FAT is too small for its clusters")
        }
        self.reader = reader
        self.bytesPerSector = bytesPerSector
        self.sectorsPerCluster = sectorsPerCluster
        self.kind = kind
        fatStart = volume.start + reserved * bytesPerSector
        fatBytes = fatSectors * bytesPerSector
        rootStart = volume.start + (reserved + fats * fatSectors) * bytesPerSector
        self.rootEntries = Int(rootEntries)
        self.rootCluster = rootCluster
        dataStart = volume.start + metadata * bytesPerSector
        clusterCount = UInt32(clusters)
    }

    var clusterSize: Int { Int(bytesPerSector * sectorsPerCluster) }

    func search() throws -> EFIBootCheck.Finding {
        guard let efi = find("EFI", in: try root(), directory: true) else { return .nothing }
        let folders = try entries(of: efi.cluster)
        if let boot = folders.first(where: { $0.matches("BOOT") && $0.isDirectory }) {
            let files = try entries(of: boot.cluster)
            if let loader = files.first(where: { $0.matches("BOOTAA64EFI") && !$0.isDirectory }) {
                return try machine(of: loader)
            }
            if files.contains(where: { $0.matches("BOOTX64 EFI") && !$0.isDirectory }) {
                return .x86Only
            }
        }
        let others = folders.filter { $0.isDirectory && !$0.matches("BOOT") && !$0.isDot }.map(\.name)
        return others.isEmpty ? .nothing : .bootEntries(others)
    }

    // A .efi file in the root, in \EFI or in a folder of \EFI; nil when only a deeper folder, or more folders than
    // the search reads, could hold one.
    func holdsProgram() throws -> Bool? {
        let root = try root()
        if root.contains(where: \.isProgram) { return true }
        guard let efi = root.first(where: { $0.isDirectory && $0.isNamed("EFI") }) else { return false }
        let inEFI = try entries(of: efi.cluster)
        if inEFI.contains(where: \.isProgram) { return true }
        let folders = inEFI.filter { $0.isDirectory && !$0.isDot }
        guard folders.count <= EFIBootCheck.searchedFolders else { return nil }
        var deeper = false
        for folder in folders {
            let inside = try entries(of: folder.cluster)
            if inside.contains(where: \.isProgram) { return true }
            deeper = deeper || inside.contains { $0.isDirectory && !$0.isDot }
        }
        return deeper ? nil : false
    }

    struct Entry {
        var shortName: [UInt8]
        var attributes: UInt8
        var cluster: UInt32
        var size: UInt32
        // From the long-name entries before it, when their run is whole and its checksum matches (ADR-0117).
        var longName: String?

        // By its long name or its 8.3 name, without regard to case.
        func isNamed(_ wanted: String) -> Bool {
            let wanted = wanted.lowercased()
            return longName?.lowercased() == wanted || name.lowercased() == wanted
        }

        var isDirectory: Bool { attributes & 0x10 != 0 }
        var isDot: Bool { shortName[0] == UInt8(ascii: ".") }

        // A file with something in it whose name ends in .efi, in either name's case.
        var isProgram: Bool {
            guard !isDirectory, size > 0 else { return false }
            return shortName[8..<11].map(Self.upper) == Array("EFI".utf8)
                || longName?.lowercased().hasSuffix(".efi") == true
        }

        // 8.3 names compare without regard to case.
        func matches(_ name: String) -> Bool {
            let padded = Array(name.utf8) + [UInt8](repeating: 0x20, count: max(0, 11 - name.utf8.count))
            return shortName.count == 11
                && zip(shortName, padded).allSatisfy { Self.upper($0) == Self.upper($1) }
        }

        var name: String {
            let base = String(decoding: shortName[0..<8], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            let suffix = String(decoding: shortName[8..<11], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            return suffix.isEmpty ? base : "\(base).\(suffix)"
        }

        private static func upper(_ byte: UInt8) -> UInt8 {
            (0x61...0x7A).contains(byte) ? byte - 0x20 : byte
        }
    }

    private func find(_ name: String, in entries: [Entry], directory: Bool) -> Entry? {
        entries.first { $0.matches(name) && $0.isDirectory == directory }
    }

    private func root() throws -> [Entry] {
        guard kind != .fat32 else { return try entries(of: rootCluster) }
        let data = try reader.read(rootStart, rootEntries * 32)
        var run = LongNameRun()
        return parse([UInt8](data), limit: rootEntries, run: &run).entries
    }

    // A directory's entries, read cluster by cluster to its end or the first free entry.
    private func entries(of first: UInt32) throws -> [Entry] {
        var found: [Entry] = []
        var run = LongNameRun()
        let clusters = EFIBootCheck.maximumDirectoryEntries * 32 / clusterSize
        let ended = try walk(from: first, steps: clusters) { cluster in
            let block = [UInt8](try reader.read(offset(of: cluster), clusterSize))
            let (entries, ended) = parse(block, limit: block.count / 32, run: &run)
            found += entries
            return !ended
        }
        guard ended else {
            throw DiskImageProblem.damagedFATVolume(
                "a directory has more than \(EFIBootCheck.maximumDirectoryEntries) entries")
        }
        return found
    }

    // Long-name entries by Microsoft's FAT specification: ordinals 1 to 20 counting down to the short entry, the first
    // with 0x40, 13 UTF-16 units each, and the checksum of the short name. A run may cross clusters.
    struct LongNameRun {
        static let longest = 20
        var parts: [Int: [UInt16]] = [:]
        var next = 0
        var checksum: UInt8 = 0

        mutating func take(_ entry: [UInt8]) {
            let ordinal = Int(entry[0] & 0x3F)
            if entry[0] & 0x40 != 0 {
                guard (1...Self.longest).contains(ordinal) else {
                    self = LongNameRun()
                    return
                }
                parts = [:]
                checksum = entry[13]
            } else if ordinal != next || entry[13] != checksum {
                self = LongNameRun()
                return
            }
            let offsets = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30]
            parts[ordinal] = offsets.map { UInt16(entry[$0]) | UInt16(entry[$0 + 1]) << 8 }
            next = ordinal - 1
        }

        // The run's name for this short entry, which ends the run either way.
        mutating func name(for shortName: [UInt8]) -> String? {
            defer { self = LongNameRun() }
            guard next == 0, !parts.isEmpty, checksum == Self.checksum(of: shortName) else { return nil }
            var units: [UInt16] = []
            for ordinal in 1...parts.count {
                guard let part = parts[ordinal] else { return nil }
                units += part
            }
            if let end = units.firstIndex(of: 0) {
                units = Array(units[..<end])
            }
            units.removeAll { $0 == 0xFFFF }
            guard !units.isEmpty else { return nil }
            return String(decoding: units, as: UTF16.self)
        }

        static func checksum(of shortName: [UInt8]) -> UInt8 {
            shortName.prefix(11).reduce(UInt8(0)) { sum, byte in
                ((sum & 1) << 7) &+ (sum >> 1) &+ byte
            }
        }
    }

    private func parse(_ block: [UInt8], limit: Int, run: inout LongNameRun) -> (entries: [Entry], ended: Bool) {
        var entries: [Entry] = []
        for index in 0..<min(limit, block.count / 32) {
            let entry = Array(block[index * 32..<(index + 1) * 32])
            if entry[0] == 0x00 { return (entries, true) }
            let attributes = entry[11]
            guard entry[0] != 0xE5 else {
                run = LongNameRun()
                continue
            }
            if attributes & 0x3F == 0x0F {
                run.take(entry)
                continue
            }
            // Other entries with the label's bit, and the volume's label.
            guard attributes & 0x0F != 0x0F, attributes & 0x08 == 0 else {
                run = LongNameRun()
                continue
            }
            let high = kind == .fat32 ? UInt32(Self.read16(entry, 20)) << 16 : 0
            let shortName = Array(entry[0..<11])
            entries.append(
                Entry(
                    shortName: shortName, attributes: attributes, cluster: high | UInt32(Self.read16(entry, 26)),
                    size: Self.read32(entry, 28), longName: run.name(for: shortName)))
        }
        return (entries, false)
    }

    // \EFI\Microsoft\Boot\bootmgfw.efi's PE machine, and whether \EFI\BOOT\BOOTAA64.EFI is beside it; nil without it.
    func windowsBootManager() throws -> (machine: UInt16, hasRemovableLoader: Bool)? {
        guard let efi = try root().first(where: { $0.isNamed("EFI") && $0.isDirectory }) else { return nil }
        let folders = try entries(of: efi.cluster)
        let removable = try folders.first(where: { $0.isNamed("BOOT") && $0.isDirectory }).map {
            try entries(of: $0.cluster).contains { $0.isNamed("BOOTAA64.EFI") && !$0.isDirectory }
        }
        guard let microsoft = folders.first(where: { $0.isNamed("Microsoft") && $0.isDirectory }),
            let boot = try entries(of: microsoft.cluster).first(where: { $0.isNamed("Boot") && $0.isDirectory }),
            let loader = try entries(of: boot.cluster).first(where: { $0.isNamed("bootmgfw.efi") && !$0.isDirectory })
        else { return nil }
        guard case .loader(let machine) = try machine(of: loader) else {
            throw DiskImageProblem.malformed("its \\EFI\\Microsoft\\Boot\\bootmgfw.efi is not a PE program")
        }
        return (machine, removable ?? false)
    }

    // \EFI\BOOT\BOOTAA64.EFI's file, as `search` finds it; nil when it is larger than `largest`.
    func removableLoader(largest: Int) throws -> Data? {
        guard let efi = find("EFI", in: try root(), directory: true),
            let boot = try entries(of: efi.cluster).first(where: { $0.matches("BOOT") && $0.isDirectory }),
            let loader = try entries(of: boot.cluster).first(where: { $0.matches("BOOTAA64EFI") && !$0.isDirectory }),
            Int(loader.size) <= largest
        else { return nil }
        let length = Int(loader.size)
        var file = Data()
        file.reserveCapacity(length)
        if length > 0 {
            _ = try walk(from: loader.cluster, steps: (length + clusterSize - 1) / clusterSize) { cluster in
                file += try reader.read(offset(of: cluster), min(clusterSize, length - file.count))
                return file.count < length
            }
        }
        guard file.count == length else { throw DiskImageProblem.damagedFATVolume("a file ends before its size") }
        return file
    }

    private func machine(of loader: Entry) throws -> EFIBootCheck.Finding {
        let length = Int(min(UInt32(EFIBootCheck.loaderHead), loader.size))
        var head: [UInt8] = []
        if length > 0 {
            _ = try walk(from: loader.cluster, steps: (length + clusterSize - 1) / clusterSize) { cluster in
                head += [UInt8](try reader.read(offset(of: cluster), min(clusterSize, length - head.count)))
                return head.count < length
            }
        }
        guard head.count >= 64, head[0] == UInt8(ascii: "M"), head[1] == UInt8(ascii: "Z") else { return .notPE }
        let header = Int(Self.read32(head, 0x3C))
        guard header <= head.count - 6, Array(head[header..<header + 4]) == [0x50, 0x45, 0, 0] else { return .notPE }
        return .loader(machine: Self.read16(head, header + 4))
    }

    // A cluster chain, read a cluster at a time while `body` asks for more, at most `steps` clusters and as many as
    // the volume has. True when the chain or `body` ended within them.
    private func walk(from first: UInt32, steps: Int, _ body: (UInt32) throws -> Bool) throws -> Bool {
        var cluster = first
        for step in 1...max(steps, 1) {
            guard cluster >= 2, cluster < clusterCount + 2 else {
                throw DiskImageProblem.damagedFATVolume("a chain reaches cluster \(cluster)")
            }
            guard step <= Int(clusterCount) else { throw DiskImageProblem.damagedFATVolume("a cluster chain loops") }
            guard try body(cluster) else { return true }
            let next = try entry(cluster)
            if next >= endOfChain { return true }
            cluster = next
        }
        return false
    }

    private var endOfChain: UInt32 {
        switch kind {
        case .fat12: 0xFF8
        case .fat16: 0xFFF8
        case .fat32: 0x0FFF_FFF8
        }
    }

    private func entry(_ cluster: UInt32) throws -> UInt32 {
        let index = UInt64(cluster)
        let position: UInt64 =
            switch kind {
            case .fat12: index + index / 2
            case .fat16: index * 2
            case .fat32: index * 4
            }
        let width = kind == .fat32 ? 4 : 2
        guard position + UInt64(width) <= fatBytes else {
            throw DiskImageProblem.damagedFATVolume("cluster \(cluster) lies past its FAT")
        }
        let bytes = [UInt8](try reader.read(fatStart + position, width))
        switch kind {
        case .fat12:
            let value = UInt32(Self.read16(bytes, 0))
            return cluster % 2 == 0 ? value & 0xFFF : value >> 4
        case .fat16:
            return UInt32(Self.read16(bytes, 0))
        case .fat32:
            return Self.read32(bytes, 0) & 0x0FFF_FFFF
        }
    }

    private func offset(of cluster: UInt32) -> UInt64 {
        dataStart + UInt64(cluster - 2) * sectorsPerCluster * bytesPerSector
    }

    static func read16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    static func read32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        GUIDPartitionTable.read32(bytes, offset)
    }
}
