import Foundation

// A macOS guest that can use less than half of its machine's memory, as its agent reads hw.memsize_usable: some
// updates installed inside a guest leave it about 1.75 GB, Apple's bug, which a revert to the snapshot from before the
// update or a new machine from a restore image undoes. OSMates reads and changes no auxiliary storage (ADR-0177).
public struct MacOSMemoryShortfall: Codable, Hashable, Sendable {
    // Bytes.
    public var usable: UInt64
    public var configured: UInt64

    // Nil while the guest can use half or more, and when it says nothing.
    public init?(usable: UInt64?, configured: UInt64) {
        guard let usable, usable > 0, configured > 0, usable < configured / 2 else { return nil }
        self.usable = usable
        self.configured = configured
    }

    // "macOS in mac1 can use only 1.8 GiB of its 8 GiB of memory."
    public func problem(machine: String) -> String {
        "macOS in \(machine) can use only \(Self.spoken(usable)) of its \(Self.spoken(configured)) of memory."
    }

    // The save before the update that `wayBack` names, as the macOS record keeps it, or any from before it.
    public func wayOut(wayBack: SnapshotReference?) -> String {
        let revert =
            wayBack.map { "Revert to snapshot \"\($0.name)\" (\($0.id.uuidString))" }
            ?? "Revert to a snapshot from before the update"
        return "This is Apple's bug after a macOS update inside the machine. \(revert), or make a new machine from a "
            + "restore image (IPSW)."
    }

    public func text(machine: String, wayBack: SnapshotReference?) -> String {
        problem(machine: machine) + " " + wayOut(wayBack: wayBack)
    }

    // The way back the macOS record keeps, else the newest save before an update from another version than the
    // running one: a save from the running version holds the bug too (ADR-0133).
    public static func wayBack(_ record: MacOSRecord?, in snapshots: [SnapshotRecord]) -> SnapshotReference? {
        if let kept = record?.wayBack, snapshots.contains(where: { $0.id == kept.id }) { return kept }
        return
            snapshots
            .filter { snapshot in
                snapshot.origin.macOSUpdate.map { $0.from != record?.version } ?? false
            }
            .max { $0.createdAt < $1.createdAt }.map(SnapshotReference.init)
    }

    // Tenths of a GiB, which tell 1.75 GB from 2.
    public static func spoken(_ bytes: UInt64) -> String {
        let tenths = (Double(bytes) / Double(1 << 30) * 10).rounded() / 10
        return tenths == tenths.rounded() ? "\(Int(tenths)) GiB" : String(format: "%.1f GiB", tenths)
    }
}
