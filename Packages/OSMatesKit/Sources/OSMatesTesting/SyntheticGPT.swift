import Foundation
import OSMatesDomain

// A GUID Partition Table as UEFI 2.10 chapter 5 lays it out, made apart from the domain's encoder, for the tests of
// a disk's growth (ADR-0088).
public enum SyntheticGPT {
    public struct Entry: Sendable {
        public var type: UUID
        public var id: UUID
        public var first: UInt64
        public var last: UInt64
        public var attributes: UInt64
        public var name: String

        public init(
            type: UUID, id: UUID = UUID(), first: UInt64, last: UInt64, attributes: UInt64 = 0, name: String = ""
        ) {
            self.type = type
            self.id = id
            self.first = first
            self.last = last
            self.attributes = attributes
            self.name = name
        }
    }

    // A macOS disk on Apple silicon: ISC, the system container, and the recovery container of 5,368,664,064 bytes last,
    // starting on a 4 KiB boundary as APFS's blocks do.
    public static func appleSilicon(diskSize: UInt64, sectorSize: UInt64 = 512) -> [Entry] {
        let lastUsable = diskSize / sectorSize - 1 - (16_384 + sectorSize - 1) / sectorSize - 1
        let recovery: UInt64 = 5_368_664_064
        let recoveryFirst = ((lastUsable + 1) * sectorSize - recovery) / 4096 * 4096 / sectorSize
        let iscFirst = 24_576 / sectorSize
        let iscBlocks = 524_288_000 / sectorSize
        return [
            Entry(type: PartitionType.appleAPFSISC, first: iscFirst, last: iscFirst + iscBlocks - 1),
            Entry(type: PartitionType.appleAPFS, first: iscFirst + iscBlocks, last: recoveryFirst - 1),
            Entry(
                type: PartitionType.appleAPFSRecovery, first: recoveryFirst,
                last: recoveryFirst + recovery / sectorSize - 1),
        ]
    }

    // The protective MBR's block, both headers and both arrays, by byte offset.
    public static func writes(
        sectorSize: UInt64 = 512, diskSize: UInt64, entries: [Entry], entryCount: Int = 128, entrySize: Int = 128,
        diskGUID: UUID = UUID()
    ) -> [(offset: UInt64, bytes: Data)] {
        let sectors = diskSize / sectorSize
        let arrayBytes = entryCount * entrySize
        let arrayBlocks = (UInt64(arrayBytes) + sectorSize - 1) / sectorSize
        var array = [UInt8](repeating: 0, count: arrayBytes)
        for (index, entry) in entries.enumerated() {
            var bytes = guid(entry.type) + guid(entry.id) + le(entry.first) + le(entry.last) + le(entry.attributes)
            bytes += Array(entry.name.utf16.prefix(36)).flatMap { le($0) }
            array.replaceSubrange(index * entrySize..<index * entrySize + bytes.count, with: bytes)
        }
        let arrayCRC = CRC32.checksum(array)
        let lastUsable = sectors - 1 - arrayBlocks - 1
        func header(my: UInt64, alternate: UInt64, entriesAt: UInt64) -> Data {
            var block = Array("EFI PART".utf8) + le(UInt32(0x0001_0000)) + le(UInt32(92)) + le(UInt32(0))
            block += le(UInt32(0)) + le(my) + le(alternate) + le(2 + arrayBlocks) + le(lastUsable) + guid(diskGUID)
            block += le(entriesAt) + le(UInt32(entryCount)) + le(UInt32(entrySize)) + le(arrayCRC)
            block.replaceSubrange(16..<20, with: le(CRC32.checksum(block)))
            return Data(block + [UInt8](repeating: 0, count: Int(sectorSize) - block.count))
        }
        var mbr = [UInt8](repeating: 0, count: Int(sectorSize))
        let record = [0, 0, 2, 0, 0xEE, 0xFF, 0xFF, 0xFF] + le(UInt32(1)) + le(UInt32(min(sectors - 1, 0xFFFF_FFFF)))
        mbr.replaceSubrange(446..<462, with: record)
        mbr[510] = 0x55
        mbr[511] = 0xAA
        return [
            (0, Data(mbr)), (sectorSize, header(my: 1, alternate: sectors - 1, entriesAt: 2)),
            (2 * sectorSize, Data(array)), ((sectors - 1 - arrayBlocks) * sectorSize, Data(array)),
            ((sectors - 1) * sectorSize, header(my: sectors - 1, alternate: 1, entriesAt: sectors - 1 - arrayBlocks)),
        ]
    }

    // The bytes `GUIDPartitionTable.parse` takes, from writes laid on a disk.
    public static func parsed(_ writes: [(offset: UInt64, bytes: Data)], diskSize: UInt64) throws
        -> GUIDPartitionTable
    {
        let head = read(writes, at: 0, length: GUIDPartitionTable.headLength)
        let location = try GUIDPartitionTable.locate(head: head, diskSize: diskSize)
        let entries = read(writes, at: location.entries.lowerBound, length: location.entries.count)
        return try GUIDPartitionTable.parse(head: head, entries: entries, diskSize: diskSize)
    }

    // What the writes put in a range, zeros elsewhere; later writes win.
    public static func read(_ writes: [(offset: UInt64, bytes: Data)], at offset: UInt64, length: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        for write in writes {
            let start = max(write.offset, offset)
            let end = min(write.offset + UInt64(write.bytes.count), offset + UInt64(length))
            guard start < end else { continue }
            let source = [UInt8](write.bytes)[Int(start - write.offset)..<Int(end - write.offset)]
            bytes.replaceSubrange(Int(start - offset)..<Int(end - offset), with: source)
        }
        return Data(bytes)
    }

    static func le<Value: FixedWidthInteger>(_ value: Value) -> [UInt8] {
        (0..<MemoryLayout<Value>.size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    // The first three fields little-endian, as UEFI writes a GUID.
    static func guid(_ id: UUID) -> [UInt8] {
        let bytes = withUnsafeBytes(of: id.uuid, Array.init)
        return Array(bytes[0..<4].reversed()) + bytes[4..<6].reversed() + bytes[6..<8].reversed() + bytes[8...]
    }
}
