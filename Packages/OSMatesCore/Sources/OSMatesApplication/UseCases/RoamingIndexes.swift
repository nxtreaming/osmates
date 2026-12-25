import Foundation
import OSMatesDomain
import Synchronization

// The index of each machine's last checkpoint, sent or received, with the mark of a run and the engine's marks. An index
// stands for the disks only without the mark and with each disk's stamp its own: they are then exactly its
// checkpoint's, and durable. Marks the index names hold every chunk changed since its checkpoint (ADR-0260 point 18).
public final class RoamingIndexes: Sendable {
    // The changes counted when the disks were exactly the checkpoint whose index comes next, and their stamps where
    // they held still while it was taken.
    private struct Exact {
        var changes: Int
        var stamps: [RoamingDiskStamp]?
    }

    private struct State {
        var changes: [VirtualMachineID: Int] = [:]
        // Lost with osmatesd, which leaves the mark.
        var exact: [VirtualMachineID: Exact] = [:]
    }

    private let files: any RoamingIndexFiles
    private let state = Mutex(State())
    let turns = KeyedTurnQueue<VirtualMachineID>()

    public init(files: any RoamingIndexFiles) {
        self.files = files
    }

    // Before anything that changes the disks. Counted before its turn: an index written meanwhile leaves the mark, or
    // takes it away before this one goes there.
    public func noteChange(of machine: VirtualMachineID) async throws {
        _ = try await countChange(of: machine)
    }

    // Before a run on the engine, which marks the chunks it changes from these: none under the index's ID where the
    // index stands for the disks, else the last run's where the disks are as it left them, else none under a new ID.
    // Nil where a disk has no stamp.
    public func noteStart(of machine: VirtualMachineID, chunkSize: Int) async throws -> DiskChanges? {
        count(machine)
        await turns.take(machine)
        defer { turns.pass(machine) }
        var changes: DiskChanges?
        if let stamps = await files.stamps(of: machine) {
            let sizes = stamps.map { (name: $0.name, size: $0.size) }
            if await !files.hasRun(machine), let index = try? await files.index(of: machine), index.isStamped(stamps),
                let id = index.changes
            {
                changes = DiskChanges(id: id, chunkSize: index.chunkSize, sizes: sizes)
            } else if let left = await files.changes(of: machine), left.isStamped(stamps) {
                changes = left.unstamped
            } else {
                changes = DiskChanges(id: UUID(), chunkSize: chunkSize, sizes: sizes)
            }
        }
        try await mark(machine)
        return changes
    }

    private func countChange(of machine: VirtualMachineID) async throws -> Int {
        let count = count(machine)
        await turns.take(machine)
        defer { turns.pass(machine) }
        try await mark(machine)
        return count
    }

    @discardableResult
    private func count(_ machine: VirtualMachineID) -> Int {
        state.withLock { state in
            state.changes[machine, default: 0] += 1
            return state.changes[machine, default: 0]
        }
    }

    // The marks a worker left describe the disks only until they change.
    private func mark(_ machine: VirtualMachineID) async throws {
        try await files.setRun(true, of: machine)
        try await files.removeChanges(of: machine)
    }

    // Heard in the step that takes the snapshot of the checkpoint whose index comes next.
    public func noteCheckpoint(of machine: VirtualMachineID, isExact: Bool) {
        state.withLock { $0.exact[machine] = isExact ? Exact(changes: $0.changes[machine, default: 0]) : nil }
    }

    // Heard once that snapshot is taken, with the stamps the disks had both before and after it, nil where they
    // differ. The index stands for the snapshot when nothing was noted since that step and it stands for the disks.
    public func noteSnapshot(of machine: VirtualMachineID, stamps: [RoamingDiskStamp]?) async -> RoamingIndex? {
        let isExact = state.withLock { state in
            state.exact[machine]?.stamps = stamps
            return state.exact[machine].map { $0.changes == state.changes[machine, default: 0] } ?? false
        }
        return isExact ? await index(standingFor: machine, stamps: stamps) : nil
    }

    // The index while it stands for the disks: no mark, and `stamps`, read once the disks were taken, its own.
    public func index(standingFor machine: VirtualMachineID, stamps: [RoamingDiskStamp]?) async -> RoamingIndex? {
        await turns.take(machine)
        defer { turns.pass(machine) }
        guard stamps != nil, await !files.hasRun(machine), let index = try? await files.index(of: machine),
            index.isStamped(stamps)
        else { return nil }
        return index
    }

    // The marks the worker of a stopped machine's last run left, while they are the disks': `stamps`, read both before
    // and after the snapshot, are theirs.
    public func changes(standingFor machine: VirtualMachineID, stamps: [RoamingDiskStamp]?) async -> DiskChanges? {
        guard stamps != nil else { return nil }
        await turns.take(machine)
        defer { turns.pass(machine) }
        guard let left = await files.changes(of: machine), left.isStamped(stamps) else { return nil }
        return left
    }

    // The mark is written before the received disks take the bundle's place, and their stamps read once they did.
    public nonisolated(nonsending) func replaceDisks(of machine: VirtualMachineID, _ replace: () async throws -> Void)
        async throws
    {
        let change = try await countChange(of: machine)
        try await replace()
        let stamps = await files.stamps(of: machine)
        state.withLock { $0.exact[machine] = Exact(changes: change, stamps: stamps) }
    }

    // An index of disks exactly its checkpoint's names new marks, which the next run on the engine begins; any other
    // names those that came with its snapshot, if any, which go on gaining every chunk changed since.
    public func setIndex(_ index: RoamingIndex?, of machine: VirtualMachineID) async throws {
        await turns.take(machine)
        defer { turns.pass(machine) }
        guard var index else { return try await files.setIndex(nil, of: machine) }
        let exact = state.withLock { state in
            let changes = state.changes[machine, default: 0]
            return state.exact.removeValue(forKey: machine).flatMap { $0.changes == changes ? $0 : nil }
        }
        guard let exact else {
            index.stamps = nil
            try await files.setRun(true, of: machine)
            return try await files.setIndex(index, of: machine)
        }
        index.stamps = exact.stamps
        index.changes = UUID()
        try await files.synchronizeDisks(of: machine)
        try await files.setIndex(index, of: machine)
        try await files.setRun(false, of: machine)
    }
}
