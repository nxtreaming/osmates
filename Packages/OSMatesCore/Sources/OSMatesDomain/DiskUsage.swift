import Foundation

// A library machine's root disk; its layout as counted after the machine last stopped, and the room on its volume
// (ADR-0053).
public struct DiskUsage: Codable, Hashable, Sendable {
    public var size: UInt64
    public var allocated: UInt64
    public var layout: DiskLayout?
    // The volume's space for data a person asked to store.
    public var volumeAvailable: UInt64?

    public init(size: UInt64, allocated: UInt64, layout: DiskLayout? = nil, volumeAvailable: UInt64? = nil) {
        self.size = size
        self.allocated = allocated
        self.layout = layout
        self.volumeAvailable = volumeAvailable
    }

    public static let fragmentedExtents = 20_000
    public static let fragmentedExtentsPerMiB = 4

    // Snapshots and clones hold such a machine longer until its disk is compacted.
    public var isFragmented: Bool {
        guard let extents = layout?.extents else { return false }
        return extents >= Self.fragmentedExtents
            && UInt64(extents) > UInt64(Self.fragmentedExtentsPerMiB) * (allocated >> 20)
    }

    // A delete of a split copy of a Windows disk in 295,835 extents took 12 to 55 seconds, past Windows' 40 (ADR-0053).
    public static let stallingExtents = 300_000

    // A running Windows guest can stall through a snapshot, a clone or a snapshot's deletion of such a disk.
    public var mayStallWindows: Bool {
        isFragmented && (layout?.extents ?? 0) >= Self.stallingExtents
    }

    // A new file written in order on the development Mac took 0.3 to 0.9 extents a MiB while more than 40 GiB stayed
    // free, and 3.8 to 7.7 as free space fell from 21 to 14 GiB.
    public static let roomForFewPieces: UInt64 = 20 << 30

    // What the volume keeps free once a compaction has written its copy; before the disk is counted, its allocated
    // bytes stand for its data.
    public var roomAfterCompaction: UInt64? {
        guard let volumeAvailable else { return nil }
        let data = layout?.compactedSize ?? allocated
        return volumeAvailable > data ? volumeAvailable - data : 0
    }

    // The copy takes the pieces the free space comes in, which may leave the disk fragmented.
    public var compactionMayStayFragmented: Bool {
        roomAfterCompaction.map { $0 < Self.roomForFewPieces } ?? false
    }
}

// How APFS keeps a disk image, which takes up to a second to count for one in many pieces.
public struct DiskLayout: Codable, Hashable, Sendable {
    public var extents: Int
    // Every 1 MiB unit that holds data: what a compaction copies.
    public var compactedSize: UInt64

    public init(extents: Int, compactedSize: UInt64) {
        self.extents = extents
        self.compactedSize = compactedSize
    }

    public static let compactionMargin: UInt64 = 1 << 30

    // The free space a compaction needs while it works.
    public var spaceToCompact: UInt64 {
        compactedSize + Self.compactionMargin
    }
}

public struct DiskCompaction: Codable, Hashable, Sendable {
    public var extentsBefore: Int
    public var extentsAfter: Int
    public var bytesWritten: UInt64
    public var elapsed: Milliseconds

    public init(extentsBefore: Int, extentsAfter: Int, bytesWritten: UInt64, elapsed: Milliseconds) {
        self.extentsBefore = extentsBefore
        self.extentsAfter = extentsAfter
        self.bytesWritten = bytesWritten
        self.elapsed = elapsed
    }
}

// A disk an import brought: its number, counted from the root disk's 1, its size, what it takes by `stat`'s blocks, and
// the source's entry it came from (ADR-0147 point 7).
public struct DataDiskUsage: Codable, Hashable, Sendable {
    public var number: Int
    public var size: UInt64
    public var allocated: UInt64
    public var from: String

    public init(number: Int, size: UInt64, allocated: UInt64, from: String) {
        self.number = number
        self.size = size
        self.allocated = allocated
        self.from = from
    }
}
