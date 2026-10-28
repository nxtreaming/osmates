import Foundation

// UEFI 2.10 chapter 5, as an untrusted guest wrote it: every field is bounded before use (ADR-0088).
public struct GUIDPartitionTable: Hashable, Sendable {
    public struct Partition: Hashable, Sendable {
        // Its entry's place in the array.
        public var index: Int
        public var type: UUID
        public var id: UUID
        // Logical blocks, the last one included.
        public var first: UInt64
        public var last: UInt64
        public var attributes: UInt64

        public var blocks: UInt64 { last - first + 1 }
    }

    public struct Location: Hashable, Sendable {
        public var sectorSize: UInt64
        public var entries: Range<UInt64>
    }

    // The protective MBR and the primary header, at 512 or 4096 bytes, are within these first bytes.
    public static let headLength = 8192
    static let signature = Array("EFI PART".utf8)
    static let minimumHeaderSize = 92
    public static let maximumEntries = 1024
    static let largestEntry = 4096

    public let sectorSize: UInt64
    public let diskGUID: UUID
    public let firstUsable: UInt64
    public private(set) var lastUsable: UInt64
    public private(set) var alternate: UInt64
    public let entriesLBA: UInt64
    public let entryCount: Int
    public let entrySize: Int
    // The array as read, so that the entries no move touches stay byte for byte.
    public private(set) var entries: Data
    public private(set) var partitions: [Partition]
    // The protective MBR's block and the primary header as read, whose other fields stay.
    let mbr: Data
    let header: Data

    public static func locate(head: Data, diskSize: UInt64) throws(GPTError) -> Location {
        let head = [UInt8](head)
        guard diskSize % 512 == 0, diskSize >= 512 * 4 else { throw .outsideDisk }
        guard
            let sectorSize = [UInt64(512), 4096].first(where: { size in
                head.count >= Int(size) + 8 && Array(head[Int(size)..<Int(size) + 8]) == signature
            })
        else { throw .notGPT }
        let header = try Self.header(Array(head[Int(sectorSize)...].prefix(Int(sectorSize))), sectorSize: sectorSize)
        let sectors = diskSize / sectorSize
        guard header.myLBA == 1, header.firstUsable <= header.lastUsable, header.lastUsable < sectors else {
            throw .badHeader("its blocks lie outside the disk")
        }
        let length = UInt64(header.count * header.size)
        let arrayBlocks = (length + sectorSize - 1) / sectorSize
        guard header.entriesLBA >= 2, header.entriesLBA < header.firstUsable,
            (header.firstUsable - header.entriesLBA) * sectorSize >= length
        else { throw .badHeader("its partition array lies outside the disk's first blocks") }
        guard header.alternate < sectors, header.alternate > header.lastUsable + arrayBlocks else {
            throw .badHeader("its backup table lies outside the disk's last blocks")
        }
        let start = header.entriesLBA * sectorSize
        return Location(sectorSize: sectorSize, entries: start..<start + length)
    }

    // `head` holds the disk's first `headLength` bytes, and `entries` the array `locate` names.
    public static func parse(head: Data, entries: Data, diskSize: UInt64) throws(GPTError) -> GUIDPartitionTable {
        let location = try locate(head: head, diskSize: diskSize)
        let bytes = [UInt8](head)
        guard bytes.count >= 512, bytes[510] == 0x55, bytes[511] == 0xAA else { throw .notProtective }
        let records = (0..<4).map { Array(bytes[446 + $0 * 16..<446 + ($0 + 1) * 16]) }
        let protective = records.filter { $0[4] == 0xEE }
        guard protective.count == 1, read32(protective[0], 8) == 1,
            records.allSatisfy({ $0[4] == 0xEE || $0.allSatisfy { $0 == 0 } })
        else { throw .notProtective }
        let sectorSize = location.sectorSize
        let header = try Self.header(
            Array(bytes[Int(sectorSize)...].prefix(Int(sectorSize))), sectorSize: sectorSize)
        let array = [UInt8](entries)
        guard array.count == location.entries.count else { throw .badHeader("its partition array is cut short") }
        guard CRC32.checksum(array) == header.entriesCRC else { throw .badEntriesChecksum }
        var partitions: [Partition] = []
        for index in 0..<header.count {
            let entry = Array(array[index * header.size..<(index + 1) * header.size])
            let type = uuid(entry, 0)
            guard entry[0..<16].contains(where: { $0 != 0 }) else { continue }
            let first = read64(entry, 32)
            let last = read64(entry, 40)
            guard first <= last, first >= header.firstUsable, last <= header.lastUsable else {
                throw .outsideUsable(index)
            }
            partitions.append(
                Partition(
                    index: index, type: type, id: uuid(entry, 16), first: first, last: last,
                    attributes: read64(entry, 48)))
        }
        let ordered = partitions.sorted { $0.first < $1.first }
        for (before, after) in zip(ordered, ordered.dropFirst()) where after.first <= before.last {
            throw .overlapping(before.index, after.index)
        }
        return GUIDPartitionTable(
            sectorSize: sectorSize, diskGUID: header.diskGUID, firstUsable: header.firstUsable,
            lastUsable: header.lastUsable, alternate: header.alternate, entriesLBA: header.entriesLBA,
            entryCount: header.count, entrySize: header.size, entries: Data(array), partitions: partitions,
            mbr: Data(bytes[0..<512]), header: Data(header.raw))
    }

    public var ordered: [Partition] {
        partitions.sorted { $0.first < $1.first }
    }

    public var arrayBlocks: UInt64 {
        (UInt64(entryCount * entrySize) + sectorSize - 1) / sectorSize
    }

    public func lastUsable(onDiskOf diskSize: UInt64) -> UInt64 {
        diskSize / sectorSize - 1 - arrayBlocks - 1
    }

    // A moved partition keeps its size, identifiers, attributes and name.
    public func growing(to diskSize: UInt64, moving index: Int? = nil, startingAt first: UInt64 = 0)
        -> GUIDPartitionTable
    {
        var table = self
        table.lastUsable = lastUsable(onDiskOf: diskSize)
        table.alternate = diskSize / sectorSize - 1
        if let index, let position = partitions.firstIndex(where: { $0.index == index }) {
            let last = first + partitions[position].blocks - 1
            table.partitions[position].first = first
            table.partitions[position].last = last
            let offset = index * entrySize
            table.entries.replaceSubrange(offset + 32..<offset + 40, with: Self.bytes(first))
            table.entries.replaceSubrange(offset + 40..<offset + 48, with: Self.bytes(last))
        }
        return table
    }

    public func encoded(diskSize: UInt64) -> [(offset: UInt64, bytes: Data)] {
        let sectors = diskSize / sectorSize
        var mbr = [UInt8](self.mbr)
        for record in 0..<4 where mbr[446 + record * 16 + 4] == 0xEE {
            let size = UInt32(min(sectors - 1, UInt64(UInt32.max)))
            mbr.replaceSubrange(446 + record * 16 + 12..<446 + record * 16 + 16, with: Self.bytes(size))
        }
        let arrayCRC = CRC32.checksum([UInt8](entries))
        let backupArray = alternate - arrayBlocks
        let primary = headerBlock(my: 1, alternate: alternate, entriesAt: entriesLBA, arrayCRC: arrayCRC)
        let backup = headerBlock(my: alternate, alternate: 1, entriesAt: backupArray, arrayCRC: arrayCRC)
        return [
            (0, Data(mbr)), (sectorSize, primary), (entriesLBA * sectorSize, entries),
            (backupArray * sectorSize, entries), (alternate * sectorSize, backup),
        ]
    }

    private func headerBlock(my: UInt64, alternate: UInt64, entriesAt: UInt64, arrayCRC: UInt32) -> Data {
        var block = [UInt8](header) + [UInt8](repeating: 0, count: Int(sectorSize) - header.count)
        block.replaceSubrange(16..<20, with: Self.bytes(UInt32(0)))
        block.replaceSubrange(24..<32, with: Self.bytes(my))
        block.replaceSubrange(32..<40, with: Self.bytes(alternate))
        block.replaceSubrange(48..<56, with: Self.bytes(lastUsable))
        block.replaceSubrange(72..<80, with: Self.bytes(entriesAt))
        block.replaceSubrange(88..<92, with: Self.bytes(arrayCRC))
        block.replaceSubrange(16..<20, with: Self.bytes(CRC32.checksum(Array(block[0..<header.count]))))
        return Data(block)
    }

    // MARK: - Fields

    private struct Header {
        var raw: [UInt8]
        var myLBA: UInt64
        var alternate: UInt64
        var firstUsable: UInt64
        var lastUsable: UInt64
        var diskGUID: UUID
        var entriesLBA: UInt64
        var count: Int
        var size: Int
        var entriesCRC: UInt32
    }

    private static func header(_ block: [UInt8], sectorSize: UInt64) throws(GPTError) -> Header {
        guard block.count == Int(sectorSize), Array(block[0..<8]) == signature else { throw .notGPT }
        let size = Int(read32(block, 12))
        guard (minimumHeaderSize...Int(sectorSize)).contains(size) else {
            throw .badHeader("it says it is \(size) bytes long")
        }
        var raw = Array(block[0..<size])
        let checksum = read32(raw, 16)
        raw.replaceSubrange(16..<20, with: [0, 0, 0, 0])
        guard CRC32.checksum(raw) == checksum else { throw .badHeaderChecksum }
        raw.replaceSubrange(16..<20, with: bytes(checksum))
        let count = Int(read32(raw, 80))
        let entrySize = Int(read32(raw, 84))
        guard (1...maximumEntries).contains(count) else { throw .badHeader("it has \(count) partition entries") }
        guard entrySize >= 128, entrySize <= largestEntry, entrySize & (entrySize - 1) == 0 else {
            throw .badHeader("its partition entries are \(entrySize) bytes long")
        }
        return Header(
            raw: raw, myLBA: read64(raw, 24), alternate: read64(raw, 32), firstUsable: read64(raw, 40),
            lastUsable: read64(raw, 48), diskGUID: uuid(raw, 56), entriesLBA: read64(raw, 72), count: count,
            size: entrySize, entriesCRC: read32(raw, 88))
    }

    static func read32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
    }

    static func read64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 | UInt64(bytes[offset + $1]) << (8 * $1) }
    }

    static func bytes<Value: FixedWidthInteger>(_ value: Value) -> [UInt8] {
        (0..<MemoryLayout<Value>.size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    // UEFI's GUIDs keep their first three fields little-endian.
    static func uuid(_ bytes: [UInt8], _ offset: Int) -> UUID {
        let field = Array(bytes[offset..<offset + 16])
        let ordered = Array(field[0..<4].reversed()) + field[4..<6].reversed() + field[6..<8].reversed() + field[8...]
        return UUID(
            uuid: (
                ordered[0], ordered[1], ordered[2], ordered[3], ordered[4], ordered[5], ordered[6], ordered[7],
                ordered[8], ordered[9], ordered[10], ordered[11], ordered[12], ordered[13], ordered[14], ordered[15]
            ))
    }
}

public enum PartitionType {
    // In RFC 4122 order; on the disk the first three fields are little-endian.
    public static let appleAPFS = UUID(
        uuid: (0x7C, 0x34, 0x57, 0xEF, 0x00, 0x00, 0x11, 0xAA, 0xAA, 0x11, 0x00, 0x30, 0x65, 0x43, 0xEC, 0xAC))
    public static let appleAPFSRecovery = UUID(
        uuid: (0x52, 0x63, 0x76, 0x72, 0x79, 0x00, 0x11, 0xAA, 0xAA, 0x11, 0x00, 0x30, 0x65, 0x43, 0xEC, 0xAC))
    public static let appleAPFSISC = UUID(
        uuid: (0x69, 0x64, 0x69, 0x61, 0x67, 0x00, 0x11, 0xAA, 0xAA, 0x11, 0x00, 0x30, 0x65, 0x43, 0xEC, 0xAC))
    public static let windowsRecovery = UUID(
        uuid: (0xDE, 0x94, 0xBB, 0xA4, 0x06, 0xD1, 0x4D, 0x40, 0xA1, 0x6A, 0xBF, 0xD5, 0x01, 0x79, 0xD6, 0xAC))
    public static let basicData = UUID(
        uuid: (0xEB, 0xD0, 0xA0, 0xA2, 0xB9, 0xE5, 0x44, 0x33, 0x87, 0xC0, 0x68, 0xB6, 0xB7, 0x26, 0x99, 0xC7))
    public static let microsoftReserved = UUID(
        uuid: (0xE3, 0xC9, 0xE3, 0x16, 0x0B, 0x5C, 0x4D, 0xB8, 0x81, 0x7D, 0xF9, 0x2D, 0xF0, 0x02, 0x15, 0xAE))
    public static let efiSystem = UUID(
        uuid: (0xC1, 0x2A, 0x73, 0x28, 0xF8, 0x1F, 0x11, 0xD2, 0xBA, 0x4B, 0x00, 0xA0, 0xC9, 0x3E, 0xC9, 0x3B))
    public static let linuxFilesystem = UUID(
        uuid: (0x0F, 0xC6, 0x3D, 0xAF, 0x84, 0x83, 0x47, 0x72, 0x8E, 0x79, 0x3D, 0x69, 0xD8, 0x47, 0x7D, 0xE4))

    public static func name(of type: UUID) -> String {
        switch type {
        case appleAPFS: "Apple_APFS"
        case appleAPFSRecovery: "Apple_APFS_Recovery"
        case appleAPFSISC: "Apple_APFS_ISC"
        case windowsRecovery: "Windows recovery"
        case basicData: "Microsoft basic data"
        case microsoftReserved: "Microsoft reserved"
        case efiSystem: "EFI system"
        case linuxFilesystem: "Linux file system"
        default: type.uuidString
        }
    }
}

// The Ethernet polynomial, reflected, seeded with ~0 and inverted at the end, as UEFI and Linux's efi.c take it.
public enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
    }

    public static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc = ~UInt32(0)
        table.withUnsafeBufferPointer { table in
            for byte in bytes {
                crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            }
        }
        return ~crc
    }
}

public enum GPTError: Error, Equatable, Sendable {
    case notGPT
    case notProtective
    case badHeader(String)
    case badHeaderChecksum
    case badEntriesChecksum
    case outsideDisk
    case outsideUsable(Int)
    case overlapping(Int, Int)
}

extension GPTError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notGPT: "the disk has no GUID partition table"
        case .notProtective: "the disk's first block is not a protective MBR"
        case .badHeader(let reason): "the partition table's header is not valid: \(reason)"
        case .badHeaderChecksum: "the partition table's header fails its checksum"
        case .badEntriesChecksum: "the partition table's entries fail their checksum"
        case .outsideDisk: "the disk is too small or not in whole blocks"
        case .outsideUsable(let index): "partition entry \(index) lies outside the disk's usable blocks"
        case .overlapping(let one, let other): "partition entries \(one) and \(other) overlap"
        }
    }
}

// No guest tool moves a partition, so the host moves macOS' recovery container in a copy of the disk (ADR-0088).
public enum MacOSDiskLayout {
    // Apple's is about 5 GiB; the host copies and hashes no more than this of a guest's disk.
    public static let largestRecovery: UInt64 = 16 << 30
    public static let alignment: UInt64 = 4096

    public static func growthPlan(_ table: GUIDPartitionTable, to size: UInt64) throws(DiskLayoutProblem)
        -> MacOSDiskGrowth
    {
        let sectorSize = table.sectorSize
        // Past every partition, as `locate` bounds the backup table.
        let oldBackup = (table.alternate - table.arrayBlocks) * sectorSize..<(table.alternate + 1) * sectorSize
        let ordered = table.ordered
        guard let last = ordered.last else { throw .noPartitions }
        if last.type == PartitionType.appleAPFS {
            return MacOSDiskGrowth(source: table, table: table.growing(to: size), move: nil, oldBackup: oldBackup)
        }
        guard last.type == PartitionType.appleAPFSRecovery else {
            throw .lastPartition(PartitionType.name(of: last.type))
        }
        guard ordered.count >= 2, ordered[ordered.count - 2].type == PartitionType.appleAPFS else {
            throw .notAfterSystem(ordered.count >= 2 ? PartitionType.name(of: ordered[ordered.count - 2].type) : nil)
        }
        let length = last.blocks * sectorSize
        guard length <= largestRecovery else { throw .recoveryTooLarge(length) }
        let end = (table.lastUsable(onDiskOf: size) + 1) * sectorSize
        let start = (end - length) / alignment * alignment
        guard start >= last.first * sectorSize else { throw .noRoom }
        let grown = table.growing(to: size, moving: last.index, startingAt: start / sectorSize)
        return MacOSDiskGrowth(
            source: table, table: grown,
            move: RecoveryMove(
                from: last.first * sectorSize..<(last.last + 1) * sectorSize, to: start..<start + length),
            oldBackup: oldBackup)
    }
}

public struct MacOSDiskGrowth: Hashable, Sendable {
    // The table as read, which the copy must still hold before anything is written.
    public var source: GUIDPartitionTable
    public var table: GUIDPartitionTable
    public var move: RecoveryMove?
    // The backup array and header at the old end, in bytes.
    public var oldBackup: Range<UInt64>
}

// In bytes. The ranges overlap when the disk grows by less than the container's size.
public struct RecoveryMove: Hashable, Sendable {
    public var from: Range<UInt64>
    public var to: Range<UInt64>
}

public enum DiskLayoutProblem: Error, Equatable, Sendable {
    case noPartitions
    case lastPartition(String)
    case notAfterSystem(String?)
    case recoveryTooLarge(UInt64)
    case noRoom
    case table(GPTError)
    // The move is made in a clone of the disk, which only a volume that clones files makes at once.
    case volumeCannotClone(String)
}

extension DiskLayoutProblem: CustomStringConvertible {
    public var description: String {
        switch self {
        case .noPartitions: "it has no partitions"
        case .lastPartition(let type): "the last partition is \(type)"
        case .notAfterSystem(let type?): "the recovery container follows \(type), not the system container"
        case .notAfterSystem(nil): "the recovery container is its only partition"
        case .recoveryTooLarge(let bytes): "its recovery container is \(DiskGrowth.spoken(bytes)), over 16 GiB"
        case .noRoom: "its recovery container cannot move to the disk's end"
        case .table(let error): error.description
        case .volumeCannotClone(let volume): "\(volume) cannot clone files"
        }
    }
}
