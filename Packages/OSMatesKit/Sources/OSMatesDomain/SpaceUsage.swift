import Foundation

// Allocated as du counts it, st_blocks times 512; logical as the sum of st_size, which du -A rounds up per entry
// (ADR-0124).
public struct SpaceUsage: Codable, Hashable, Sendable {
    public var logical: UInt64
    public var allocated: UInt64

    public init(logical: UInt64 = 0, allocated: UInt64 = 0) {
        self.logical = logical
        self.allocated = allocated
    }

    public static func + (lhs: SpaceUsage, rhs: SpaceUsage) -> SpaceUsage {
        SpaceUsage(logical: lhs.logical + rhs.logical, allocated: lhs.allocated + rhs.allocated)
    }

    public static func += (lhs: inout SpaceUsage, rhs: SpaceUsage) {
        lhs = lhs + rhs
    }
}

public struct SnapshotSpace: Codable, Hashable, Sendable {
    public var id: UUID
    public var usage: SpaceUsage

    public init(id: UUID, usage: SpaceUsage) {
        self.id = id
        self.usage = usage
    }
}

// A library machine's bundle, which holds its snapshots: their part counts in the bundle's figure too.
public struct MachineSpace: Codable, Hashable, Sendable {
    public var bundle: SpaceUsage
    public var snapshots: [SnapshotSpace]

    public init(bundle: SpaceUsage, snapshots: [SnapshotSpace] = []) {
        self.bundle = bundle
        self.snapshots = snapshots
    }

    public var snapshotsTotal: SpaceUsage {
        snapshots.reduce(SpaceUsage()) { $0 + $1.usage }
    }

    public func snapshot(_ id: UUID) -> SpaceUsage? {
        snapshots.first { $0.id == id }?.usage
    }
}
