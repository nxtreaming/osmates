import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// The first 34 and last 33 sectors of winbase-dd8add0's disk, read on the host, whose GPT Windows Setup wrote: the
// protective MBR's partition record, both headers and both arrays, without the MBR's boot code.
enum WindowsBaseGPT {
    static let diskSize: UInt64 = 64 << 30
    static let mbrRecord = "AAACAO7+P6EBAAAA/////w=="
    static let header =
        "RUZJIFBBUlQAAAEAXAAAAD5TZygAAAAAAQAAAAAAAAD///8HAAAAACIAAAAAAAAA3v//BwAAAADIkMAeZdA7SoMbGSkZ4f1XAgAAAAAAAACAAAAAgAAAANVxFG0="
    static let entries =
        "KHMqwR/40hG6SwCgyT7JOzirBwx4kcBPm4XsVGwrzNQACAAAAAAAAP8nCAAAAAAAAAAAAAAAAIBFAEYASQAgAHMAeQBzAHQAZQBtACAAcABhAHIAdABpAHQAaQBvAG4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAW48njXAu4TYF9+S3wAhWuwRK9Fz1N/UuU5Ot/UImqugAoCAAAAAAA/6cIAAAAAAAAAAAAAAAAgE0AaQBjAHIAbwBzAG8AZgB0ACAAcgBlAHMAZQByAHYAZQBkACAAcABhAHIAdABpAHQAaQBvAG4AAAAAAAAAAAAAAAAAAAAAAKKg0OvluTNEh8BotrcmmcfeJnrXnSghQ4BAlgOOrsvCAKgIAAAAAAD/R+UHAAAAAAAAAAAAAAAAQgBhAHMAaQBjACAAZABhAHQAYQAgAHAAYQByAHQAaQB0AGkAbwBuAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAApLuU3tEGQE2har/VAXnWrElHZVlenyZCimU1DZSE0ZEASOUHAAAAAP/v/wcAAAAAAQAAAAAAAIA="
    static let backupHeader =
        "RUZJIFBBUlQAAAEAXAAAALVN0kQAAAAA////BwAAAAABAAAAAAAAACIAAAAAAAAA3v//BwAAAADIkMAeZdA7SoMbGSkZ4f1X3///BwAAAACAAAAAgAAAANVxFG0="

    static func bytes(_ base64: String) -> Data {
        Data(base64Encoded: base64) ?? Data()
    }

    // The disk's first 34 sectors.
    static var head: Data {
        var head = [UInt8](repeating: 0, count: 34 * 512)
        head.replaceSubrange(446..<462, with: bytes(mbrRecord))
        head[510] = 0x55
        head[511] = 0xAA
        head.replaceSubrange(512..<604, with: bytes(header))
        head.replaceSubrange(1024..<1464, with: bytes(entries))
        return Data(head)
    }

    static func table() throws -> GUIDPartitionTable {
        let head = Self.head
        let location = try GUIDPartitionTable.locate(
            head: head.prefix(GUIDPartitionTable.headLength), diskSize: diskSize)
        let array = head[Int(location.entries.lowerBound)..<Int(location.entries.upperBound)]
        return try GUIDPartitionTable.parse(
            head: head.prefix(GUIDPartitionTable.headLength), entries: Data(array), diskSize: diskSize)
    }
}

struct GUIDPartitionTableTests {
    @Test func readsAWindowsBasesTable() throws {
        let table = try WindowsBaseGPT.table()
        #expect(table.sectorSize == 512)
        #expect(table.firstUsable == 34 && table.lastUsable == 134_217_694)
        #expect(table.diskGUID.uuidString == "1EC090C8-D065-4A3B-831B-192919E1FD57")
        #expect(table.entryCount == 128 && table.entrySize == 128)
        #expect(
            table.partitions.map(\.type) == [
                PartitionType.efiSystem, PartitionType.microsoftReserved, PartitionType.basicData,
                PartitionType.windowsRecovery,
            ])
        #expect(table.partitions.map(\.first) == [2048, 534_528, 567_296, 132_466_688])
        #expect(table.partitions.map(\.last) == [534_527, 567_295, 132_466_687, 134_213_631])
        #expect(table.partitions[3].attributes == 0x8000_0000_0000_0001)
        #expect(table.partitions[3].blocks * 512 == 853 << 20)
    }

    // Windows' own backup header and array, as the encoder writes them for the same disk.
    @Test func writesTheTablesAsWindowsDid() throws {
        let table = try WindowsBaseGPT.table()
        let writes = table.encoded(diskSize: WindowsBaseGPT.diskSize)
        let head = WindowsBaseGPT.head
        #expect(writes[1].offset == 512 && writes[1].bytes == head[512..<1024])
        #expect(writes[2].offset == 1024 && writes[2].bytes == head[1024..<17_408])
        #expect(writes[3].offset == (134_217_727 - 32) * 512 && writes[3].bytes == head[1024..<17_408])
        let backup = writes[4]
        #expect(backup.offset == 134_217_727 * 512)
        #expect(backup.bytes.prefix(92) == WindowsBaseGPT.bytes(WindowsBaseGPT.backupHeader))
        #expect(backup.bytes.dropFirst(92).allSatisfy { $0 == 0 })
    }

    @Test func checksumsAsUEFIDoes() {
        #expect(CRC32.checksum(Array("123456789".utf8)) == 0xCBF4_3926)
        #expect(CRC32.checksum([]) == 0)
    }

    static func refusal(_ change: (inout [UInt8]) -> Void, diskSize: UInt64 = WindowsBaseGPT.diskSize) -> GPTError? {
        var head = [UInt8](WindowsBaseGPT.head)
        change(&head)
        let bytes = Data(head)
        do {
            let location = try GUIDPartitionTable.locate(
                head: bytes.prefix(GUIDPartitionTable.headLength), diskSize: diskSize)
            let entries =
                location.entries.upperBound <= UInt64(bytes.count)
                ? Data(bytes[Int(location.entries.lowerBound)..<Int(location.entries.upperBound)]) : Data()
            _ = try GUIDPartitionTable.parse(
                head: bytes.prefix(GUIDPartitionTable.headLength), entries: entries, diskSize: diskSize)
            return nil
        } catch {
            return error
        }
    }

    // The header's fields set to `value`, with its checksum made good again, so that the bound itself refuses.
    static func header(_ head: inout [UInt8], _ offset: Int, _ value: [UInt8]) {
        head.replaceSubrange(512 + offset..<512 + offset + value.count, with: value)
        head.replaceSubrange(528..<532, with: [0, 0, 0, 0])
        let crc = CRC32.checksum(Array(head[512..<604]))
        head.replaceSubrange(528..<532, with: (0..<4).map { UInt8(truncatingIfNeeded: crc >> (8 * $0)) })
    }

    static func le32(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    @Test func refusesATableThatFailsItsBounds() {
        #expect(Self.refusal { $0[512] = 0x46 } == .notGPT)
        #expect(Self.refusal { $0[540] ^= 1 } == .badHeaderChecksum)
        #expect(Self.refusal { $0[1100] ^= 1 } == .badEntriesChecksum)
        #expect(Self.refusal { $0[510] = 0 } == .notProtective)
        #expect(Self.refusal { Self.header(&$0, 80, Self.le32(0)) } == .badHeader("it has 0 partition entries"))
        #expect(Self.refusal { Self.header(&$0, 80, Self.le32(1025)) } == .badHeader("it has 1025 partition entries"))
        #expect(
            Self.refusal { Self.header(&$0, 84, Self.le32(100)) }
                == .badHeader("its partition entries are 100 bytes long"))
        #expect(
            Self.refusal { Self.header(&$0, 72, [0xFF, 0xFF, 0xFF, 0x0F, 0, 0, 0, 0]) }
                == .badHeader("its partition array lies outside the disk's first blocks"))
        #expect(Self.refusal({ _ in }, diskSize: 32 << 30) == .badHeader("its blocks lie outside the disk"))
    }

    static func le64(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    // Fields a guest writes, which the plan multiplies or subtracts: a header that passes its checksum still fails.
    @Test func refusesAnArrayOrABackupTableAGuestPutsAnywhere() {
        let array = GPTError.badHeader("its partition array lies outside the disk's first blocks")
        for entriesLBA in [UInt64(1) << 55, .max, 33] {
            #expect(Self.refusal { Self.header(&$0, 72, Self.le64(entriesLBA)) } == array, "\(entriesLBA)")
        }
        let backup = GPTError.badHeader("its backup table lies outside the disk's last blocks")
        // 0 and 1 are below the array's 32 blocks, 100,000,000 is inside C:, and 134,217,726 leaves no room for the array.
        for alternate in [UInt64(0), 1, 31, 100_000_000, 134_217_726] {
            #expect(Self.refusal { Self.header(&$0, 32, Self.le64(alternate)) } == backup, "\(alternate)")
        }
        // A last usable block in the backup array.
        #expect(Self.refusal { Self.header(&$0, 48, Self.le64(134_217_700)) } == backup)
    }

    static func gpt(_ entries: [SyntheticGPT.Entry], sectorSize: UInt64 = 512, diskSize: UInt64 = 64 << 30)
        -> GPTError?
    {
        let writes = SyntheticGPT.writes(sectorSize: sectorSize, diskSize: diskSize, entries: entries)
        do {
            _ = try SyntheticGPT.parsed(writes, diskSize: diskSize)
            return nil
        } catch {
            return error as? GPTError
        }
    }

    @Test func refusesOverlapsAndPartitionsPastTheUsableEnd() {
        let overlapping = [
            SyntheticGPT.Entry(type: PartitionType.appleAPFS, first: 48, last: 10_000),
            SyntheticGPT.Entry(type: PartitionType.appleAPFSRecovery, first: 9_000, last: 20_000),
        ]
        #expect(Self.gpt(overlapping) == .overlapping(0, 1))
        let pastTheEnd = [SyntheticGPT.Entry(type: PartitionType.appleAPFS, first: 48, last: (64 << 21) - 33)]
        #expect(Self.gpt(pastTheEnd) == .outsideUsable(0))
        #expect(Self.gpt([SyntheticGPT.Entry(type: PartitionType.appleAPFS, first: 10, last: 20)]) == .outsideUsable(0))
    }

    // A grown disk: the backup header at the new last block, its array before it, and the protective MBR's size.
    @Test(arguments: [UInt64(512), 4096])
    func writesTheTablesForAGrownDisk(sectorSize: UInt64) throws {
        let before: UInt64 = 64 << 30
        let after: UInt64 = 80 << 30
        let entries = SyntheticGPT.appleSilicon(diskSize: before, sectorSize: sectorSize)
        let table = try SyntheticGPT.parsed(
            SyntheticGPT.writes(sectorSize: sectorSize, diskSize: before, entries: entries), diskSize: before)
        let grown = table.growing(to: after)
        let writes = grown.encoded(diskSize: after)
        let last = after / sectorSize - 1
        let arrayBlocks: UInt64 = sectorSize == 512 ? 32 : 4
        #expect(grown.lastUsable == last - arrayBlocks - 1)
        #expect(writes[3].offset == (last - arrayBlocks) * sectorSize)
        #expect(writes[4].offset == last * sectorSize)
        let mbr = [UInt8](writes[0].bytes)
        #expect(GUIDPartitionTableTests.read32(mbr, 458) == UInt32(last))
        let reread = try SyntheticGPT.parsed(writes, diskSize: after)
        #expect(reread.partitions == table.partitions)
        #expect(reread.entries == table.entries, "untouched entries stay byte for byte")
        #expect(reread.lastUsable == grown.lastUsable && reread.alternate == last)
        // The backup header checks out as the primary does.
        let backup = [UInt8](writes[4].bytes)
        #expect(Array(backup[0..<8]) == Array("EFI PART".utf8))
        #expect(GUIDPartitionTableTests.read64(backup, 24) == last && GUIDPartitionTableTests.read64(backup, 32) == 1)
        #expect(GUIDPartitionTableTests.read64(backup, 72) == last - arrayBlocks)
    }

    @Test func capsTheProtectiveMBRsSizeAbove2TiB() throws {
        let size: UInt64 = 2048 << 30
        let table = try SyntheticGPT.parsed(
            SyntheticGPT.writes(diskSize: 64 << 30, entries: SyntheticGPT.appleSilicon(diskSize: 64 << 30)),
            diskSize: 64 << 30)
        let mbr = [UInt8](table.growing(to: size + (1 << 30)).encoded(diskSize: size + (1 << 30))[0].bytes)
        #expect(Self.read32(mbr, 458) == 0xFFFF_FFFF)
    }

    static func read32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
    }

    static func read64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 | UInt64(bytes[offset + $1]) << (8 * $1) }
    }
}

struct MacOSDiskLayoutTests {
    static let before: UInt64 = 64 << 30

    static func table(_ entries: [SyntheticGPT.Entry], diskSize: UInt64 = before) throws -> GUIDPartitionTable {
        try SyntheticGPT.parsed(SyntheticGPT.writes(diskSize: diskSize, entries: entries), diskSize: diskSize)
    }

    @Test func movesTheRecoveryContainerToTheNewEnd() throws {
        let table = try Self.table(SyntheticGPT.appleSilicon(diskSize: Self.before))
        let plan = try MacOSDiskLayout.growthPlan(table, to: 80 << 30)
        let move = try #require(plan.move)
        let recovery = try #require(table.partitions.last)
        #expect(move.from == recovery.first * 512..<(recovery.last + 1) * 512)
        #expect(move.to.count == move.from.count && move.to.count == 5_368_664_064)
        #expect(move.to.lowerBound % 4096 == 0)
        let newEnd = (plan.table.lastUsable + 1) * 512
        #expect(move.to.upperBound <= newEnd && newEnd - move.to.upperBound < 4096)
        let moved = try #require(plan.table.partitions.last)
        #expect(moved.first * 512 == move.to.lowerBound && moved.blocks == recovery.blocks)
        #expect(moved.id == recovery.id && moved.type == recovery.type && moved.attributes == recovery.attributes)
        #expect(plan.table.partitions.dropLast() == table.partitions.dropLast())
        #expect(plan.oldBackup == (table.alternate - 32) * 512..<(table.alternate + 1) * 512)
        #expect(plan.source == table)
    }

    // Grown by less than the container, the ranges overlap, and the copy runs from the end backwards.
    @Test func overlapsWhenTheDiskGrowsLittle() throws {
        let table = try Self.table(SyntheticGPT.appleSilicon(diskSize: Self.before))
        let plan = try MacOSDiskLayout.growthPlan(table, to: Self.before + (1 << 30))
        let move = try #require(plan.move)
        #expect(move.to.lowerBound > move.from.lowerBound && move.to.lowerBound < move.from.upperBound)
    }

    // A second growth before a boot moves it again, from where the first left it.
    @Test func movesItAgainAtASecondGrowth() throws {
        let first = try MacOSDiskLayout.growthPlan(
            try Self.table(SyntheticGPT.appleSilicon(diskSize: Self.before)), to: 72 << 30)
        let writes = first.table.encoded(diskSize: 72 << 30)
        let grown = try SyntheticGPT.parsed(writes, diskSize: 72 << 30)
        let second = try MacOSDiskLayout.growthPlan(grown, to: 96 << 30)
        let firstMove = try #require(first.move)
        let secondMove = try #require(second.move)
        #expect(secondMove.from == firstMove.to)
        #expect(secondMove.to.upperBound > 95 << 30)
    }

    @Test func refusesOtherLayouts() throws {
        let entries = SyntheticGPT.appleSilicon(diskSize: Self.before)
        var notLast = entries
        notLast[2].last -= 2048
        notLast.append(
            SyntheticGPT.Entry(type: PartitionType.basicData, first: entries[2].last - 2047, last: entries[2].last))
        #expect(throws: DiskLayoutProblem.lastPartition("Microsoft basic data")) {
            _ = try MacOSDiskLayout.growthPlan(try Self.table(notLast), to: 80 << 30)
        }
        var afterISC = entries
        afterISC[1].type = PartitionType.appleAPFSISC
        #expect(throws: DiskLayoutProblem.notAfterSystem("Apple_APFS_ISC")) {
            _ = try MacOSDiskLayout.growthPlan(try Self.table(afterISC), to: 80 << 30)
        }
        var between = entries
        between[1].last -= 2048
        between.insert(
            SyntheticGPT.Entry(type: PartitionType.basicData, first: entries[1].last - 2047, last: entries[1].last),
            at: 2)
        #expect(throws: DiskLayoutProblem.notAfterSystem("Microsoft basic data")) {
            _ = try MacOSDiskLayout.growthPlan(try Self.table(between), to: 80 << 30)
        }
        var large = entries
        large[1].last -= (12 << 30) / 512
        large[2].first -= (12 << 30) / 512
        #expect(throws: DiskLayoutProblem.recoveryTooLarge(large[2].blocks * 512)) {
            _ = try MacOSDiskLayout.growthPlan(try Self.table(large), to: 80 << 30)
        }
    }

    @Test func aSystemContainerLastGrowsWithoutAMove() throws {
        let entries = Array(SyntheticGPT.appleSilicon(diskSize: Self.before).prefix(2))
        let plan = try MacOSDiskLayout.growthPlan(try Self.table(entries), to: 80 << 30)
        #expect(plan.move == nil)
        #expect(plan.table.lastUsable == (80 << 21) - 34)
    }
}

extension SyntheticGPT.Entry {
    var blocks: UInt64 { last - first + 1 }
}
