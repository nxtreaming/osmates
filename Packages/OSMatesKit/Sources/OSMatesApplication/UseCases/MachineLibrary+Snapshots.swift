import Foundation
import OSMatesDomain

// Snapshots (ADR-0013, ADR-0079).
extension MachineLibrary {
    public func snapshots(of machine: MachineConfiguration) async throws -> [SnapshotRecord] {
        try await storing { try await store.snapshots(of: machine.id) }
    }

    public func snapshotDetails(of machine: MachineConfiguration, includingReclaimableBytes: Bool) async throws
        -> [SnapshotDetails]
    {
        var details: [SnapshotDetails] = []
        for record in try await snapshots(of: machine) {
            details.append(
                await store.details(
                    of: record, of: machine.id, includingReclaimableBytes: includingReclaimableBytes))
        }
        return details
    }

    // By identifier, or by a name only one snapshot has.
    public func snapshot(named name: String, of machine: MachineConfiguration) async throws -> SnapshotRecord {
        do {
            return try await snapshots(of: machine).find(name)
        } catch SnapshotError.ambiguousName(let name, let ids) {
            throw ServiceError.ambiguousSnapshot(name, ids)
        } catch SnapshotError.noSuchSnapshot(let name) {
            throw ServiceError.noSuchSnapshot(name)
        }
    }

    // Among the snapshots programs in the guest took only, by identifier or by a name only one of them has (ADR-0131).
    public func guestSnapshot(named name: String, of machine: MachineConfiguration) async throws -> SnapshotRecord {
        do {
            return try await snapshots(of: machine).takenByGuest.find(name)
        } catch SnapshotError.ambiguousName(let name, let ids) {
            throw ServiceError.invalidInput(GuestHostWords.ambiguous(name, ids: ids))
        } catch SnapshotError.noSuchSnapshot(let name) {
            throw ServiceError.invalidInput(GuestHostWords.noGuestSnapshot(name, of: machine.name))
        }
    }

    // A name programs in the guest give is checked against their own snapshots: the person's names stay theirs.
    public func checkFreeGuestName(_ name: String, of machine: MachineConfiguration) async throws {
        do {
            try SnapshotRecord.validate(name: name)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        if try await snapshots(of: machine).takenByGuest.contains(where: { $0.name == name }) {
            throw ServiceError.invalidInput(GuestHostWords.nameInUse(name, of: machine.name))
        }
    }

    // What the volume keeps beside the machine's disk as it is now, and its memory file, for a snapshot programs in the
    // guest or an agent ask for (ADR-0131, ADR-0079).
    public func snapshotRoom(for machine: MachineConfiguration, memory: Bool) async throws -> SnapshotRoom {
        let volume = try await libraryVolume(of: machine)
        let allocated = await store.diskUsage(of: machine.id)?.allocated ?? 0
        return SnapshotRoom(
            free: volume.free, floor: roomToRun(), allocated: allocated,
            memory: memory ? SavedStateFiles.spaceNeeded(forMemory: machine.memorySize) : nil)
    }

    public func changeGuestNotice(of id: VirtualMachineID, _ change: @Sendable (GuestNotice) -> GuestNotice)
        async throws
        -> GuestNotice
    {
        guard var machine = try await machines().first(where: { $0.id == id }) else {
            throw ServiceError.unknownMachine(id)
        }
        let notice = change(machine.guestNotice ?? GuestNotice())
        machine.guestNotice = notice
        try await storing { [machine] in try await store.update(machine) }
        return notice
    }

    // Take Snapshot and Rename give a name no other snapshot of the machine has.
    public func checkFreeName(_ name: String, of machine: MachineConfiguration, besides id: UUID? = nil) async throws {
        do {
            try SnapshotRecord.validate(name: name)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        if try await snapshots(of: machine).contains(where: { $0.name == name && $0.id != id }) {
            throw ServiceError.snapshotNameInUse(name)
        }
    }

    public func newSnapshot(
        named name: String?, origin: SnapshotOrigin = .manual, hardware: MachineHardware, includingMemory: Bool,
        partitionGrowth: PartitionGrowth? = nil, windowsDrivers: WindowsDriverRecord? = nil
    ) throws -> SnapshotRecord {
        let now = Date.now
        let record = SnapshotRecord(
            name: name ?? origin.automaticName ?? now.formatted(.iso8601), createdAt: now,
            includesMemory: includingMemory, hostBuild: includingMemory ? hostBuild : nil, origin: origin,
            hardware: hardware, partitionGrowth: partitionGrowth, windowsDrivers: windowsDrivers)
        do {
            try record.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        return record
    }

    public nonisolated func stagedSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) -> URL {
        store.bundle(for: machine.id).stagedSnapshot(snapshot.id).url
    }

    public nonisolated func savedState(of snapshot: SnapshotRecord, of machine: MachineConfiguration) -> URL {
        store.bundle(for: machine.id).snapshot(snapshot.id).savedState.url
    }

    public func stageSnapshot(
        _ snapshot: SnapshotRecord, of machine: MachineConfiguration, withSuspendedMemory: Bool = false
    ) async throws {
        try await storing {
            try await store.stageSnapshot(snapshot.id, of: machine.id, withSuspendedMemory: withSuspendedMemory)
        }
    }

    public func commitSnapshot(_ snapshot: SnapshotRecord, screen: Data? = nil, of machine: MachineConfiguration)
        async throws
    {
        try await storing { try await store.commitSnapshot(snapshot, screen: screen, of: machine.id) }
    }

    public func updateSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async throws {
        try await storing { try await store.updateSnapshot(snapshot, of: machine.id) }
    }

    public func snapshotScreen(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async throws -> Data? {
        try await storing { try await store.snapshotScreen(snapshot.id, of: machine.id) }
    }

    public func discardStagedSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async {
        await store.discardStagedSnapshot(snapshot.id, of: machine.id)
    }

    public func deleteSnapshot(_ snapshot: SnapshotRecord, of machine: MachineConfiguration) async throws {
        guard !revertTargets.contains(snapshot.id) else { throw ServiceError.machineBeingReverted(machine.name) }
        try await storing { try await store.deleteSnapshot(snapshot.id, of: machine.id) }
    }

    // Until `endRevert`, so that no retention or deletion takes the snapshot from under the revert.
    public func beginRevert(to snapshot: SnapshotRecord) {
        revertTargets.insert(snapshot.id)
    }

    public func endRevert(to snapshot: SnapshotRecord) {
        revertTargets.remove(snapshot.id)
    }

    // After an automatic snapshot or a lower keep: the oldest of each of `kinds` beyond the policy's keep, leaving the
    // revert targets and a macOS machine's way back alone. Returns those deleted, and why it stopped if a deletion failed, which leaves the snapshot
    // that caused it in place (ADR-0079).
    public func prune(_ machine: MachineConfiguration, kinds: [SnapshotOrigin.Kind]) async
        -> (pruned: [SnapshotRecord], failure: String?)
    {
        let current = (try? await machines().first { $0.id == machine.id }) ?? machine
        let snapshots: [SnapshotRecord]
        do {
            snapshots = try await self.snapshots(of: current).filter { !revertTargets.contains($0.id) }
        } catch {
            return ([], String(describing: error))
        }
        var pruned: [SnapshotRecord] = []
        let spared = current.sparedSnapshots
        for snapshot in kinds.flatMap({ current.snapshotPolicy.prunable(snapshots, of: $0, sparing: spared) })
        where !revertTargets.contains(snapshot.id) {
            do {
                try await deleteSnapshot(snapshot, of: current)
            } catch {
                return (pruned, (error as? ServiceError)?.description ?? String(describing: error))
            }
            pruned.append(snapshot)
        }
        return (pruned, nil)
    }

    public static let keptSessionSnapshots = 3

    // The last 3 snapshots of agents' sessions stay, the latest of every session still live, and those the person keeps;
    // older ones go once a new one is taken (ADR-0077 point 10, ADR-0079).
    public func trimSessionSnapshots(of machine: MachineConfiguration) async {
        let sessions = ((try? await snapshots(of: machine)) ?? []).filter { $0.session != nil && !$0.isKept }
            .sorted { $0.createdAt < $1.createdAt }
        var kept = Set(sessions.suffix(Self.keptSessionSnapshots).map(\.id))
        for snapshot in sessions.reversed() {
            guard let mark = snapshot.session, mark.isLive else { continue }
            if !sessions.contains(where: { kept.contains($0.id) && $0.session?.session == mark.session }) {
                kept.insert(snapshot.id)
            }
        }
        for snapshot in sessions where !kept.contains(snapshot.id) {
            try? await deleteSnapshot(snapshot, of: machine)
        }
    }

    // Every revert gives a Windows machine a new VM generation, with memory or without: the guest runs again from a
    // state it ran from before. A memory snapshot puts back the processors, memory, display and processor model it was
    // saved with (ADR-0096), so that the memory meets its configuration; a disk snapshot keeps today's. The disk's
    // size follows the disk (ADR-0079), and so does a growth its guest had yet to make (ADR-0088). Returns the machine
    // as it is now.
    // The guest hears of every revert from the notice this write carries, with why its memory stays out when the
    // revert starts the disk instead (ADR-0131).
    public func revert(
        _ machine: MachineConfiguration, to snapshot: SnapshotRecord, by who: GuestNotice.Revert.Who = .person,
        bootedBecause reason: String? = nil
    ) async throws -> MachineConfiguration {
        // Read before the files go back, so that a reverted machine never keeps its generation.
        let volume =
            machine.engine == .hypervisor
            ? try await storing { try await store.volumeIdentifier(of: machine.id) } : nil
        let firmwareBack = await store.snapshotHoldsFirmware(snapshot.id, of: machine.id)
        try await storing { try await store.revert(machine.id, to: snapshot.id) }
        guard var current = try await machines().first(where: { $0.id == machine.id }) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        let recorded = current
        // The disc goes back with the drive its memory holds (ADR-0152).
        if snapshot.includesMemory {
            current.hardware = snapshot.hardware
            current.disc = snapshot.disc
        }
        current.diskSize = snapshot.hardware.diskSize
        current.partitionGrowth = snapshot.partitionGrowth
        // The firmware.fd the snapshot held came back with its record; one without keeps the machine's (ADR-0172).
        if firmwareBack {
            current.firmware = snapshot.firmware
        }
        // The guest's drivers are the snapshot's; a revert that takes the app's set away keeps it from installing by
        // itself again (ADR-0114).
        let set = WindowsDriverSet.current.id
        if snapshot.windowsDrivers?.set == set {
            current.windowsDriversUndone = nil
        } else if recorded.windowsDrivers?.set == set {
            current.windowsDriversUndone = set
        }
        current.windowsDrivers = snapshot.windowsDrivers
        current.guestNotice = (current.guestNotice ?? GuestNotice()).reverted(
            GuestNotice.Revert(snapshot, at: .now, by: who, bootedBecause: reason))
        // The guest's macOS is the snapshot's, which its agent reports at the next connection (ADR-0133).
        current.macOS = nil
        // The snapshot keeps the state it goes back to, so its next start saves nothing (ADR-0094).
        let recordedBuild = recordsBuild(in: &current)
        if current != recorded || recordedBuild {
            try await storing { [current] in try await store.update(current) }
        }
        guard machine.engine == .hypervisor else { return current }
        return try await renewGeneration(of: current, onVolume: volume)
    }
}
