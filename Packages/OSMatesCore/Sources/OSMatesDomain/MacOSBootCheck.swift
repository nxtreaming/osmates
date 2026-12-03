import Foundation

// Whether an untrusted disk holds macOS for Virtualization.framework: a valid primary GPT of 512-byte blocks with an
// Apple_APFS_ISC and an Apple_APFS partition. The containers are not read (ADR-0147 point 1).
public enum MacOSBootCheck {
    public static func check(size: UInt64, read: EFIBootCheck.Read) -> MacBoot? {
        guard size >= UInt64(GUIDPartitionTable.headLength),
            let head = try? read(0, GUIDPartitionTable.headLength),
            let location = try? GUIDPartitionTable.locate(head: head, diskSize: size), location.sectorSize == 512,
            location.entries.upperBound <= size,
            let entries = try? read(location.entries.lowerBound, location.entries.count),
            let table = try? GUIDPartitionTable.parse(head: head, entries: entries, diskSize: size)
        else { return nil }
        let partitions = table.ordered
        guard partitions.contains(where: { $0.type == PartitionType.appleAPFSISC }),
            let container = partitions.first(where: { $0.type == PartitionType.appleAPFS })
        else { return nil }
        return MacBoot(
            container: UInt32(container.index + 1), firstLBA: container.first, blocks: container.blocks,
            partitionGUID: container.id,
            hasRecovery: partitions.contains { $0.type == PartitionType.appleAPFSRecovery })
    }
}
