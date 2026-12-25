import Foundation
import OSMatesDomain

// The library's machines as roaming sees them (ADR-0260 points 8 to 10, 13 and 16 to 18): through the supervisor, which
// changes a bundle in the machine's turn, and the bundle's files.
public struct LibraryRoamingBundles: RoamingBundles {
    private let supervisor: VirtualMachineSupervisor
    private let files: any RoamingBundleFiles
    // What this build's libtpms writes, which a checkpoint of a machine with a TPM names.
    private let libtpmsProfile: String?
    private let indexes: RoamingIndexes

    public init(supervisor: VirtualMachineSupervisor, files: any RoamingBundleFiles, libtpmsProfile: String?) {
        self.supervisor = supervisor
        self.files = files
        self.libtpmsProfile = libtpmsProfile
        indexes = RoamingIndexes(files: files)
    }

    private var library: MachineLibrary { supervisor.library }

    public func machine(named name: String) async throws -> RoamingBundle {
        try await bundle(library.machine(named: name))
    }

    public func machine(roamingID: String) async -> RoamingBundle? {
        guard let machine = try? await library.machines().first(where: { $0.roaming?.roamingID == roamingID }) else {
            return nil
        }
        return await bundle(machine)
    }

    public func machines(roamingThrough store: String) async -> [RoamingBundle] {
        var found: [RoamingBundle] = []
        for machine in (try? await library.machines()) ?? [] where machine.roaming?.store == store {
            found.append(await bundle(machine))
        }
        return found
    }

    private func bundle(_ machine: MachineConfiguration) async -> RoamingBundle {
        let state = await supervisor.roamingState(of: machine.id)
        return RoamingBundle(
            configuration: machine, isRunning: state?.running ?? false, isSuspended: state?.suspended ?? false)
    }

    public func setRoaming(_ roaming: MachineRoaming?, of machine: VirtualMachineID) async throws {
        _ = try await supervisor.updateRoaming(of: machine) { $0.roaming = roaming }
    }

    public func machineKeys(of machine: VirtualMachineID) async throws -> MachineKeys {
        try await supervisor.roamingKeys(of: machine)
    }

    public func sealKeys(_ keys: MachineKeys, of machine: VirtualMachineID, to recipients: [KeyProtector.Recipient])
        async throws
    {
        try await supervisor.sealRoamingKeys(keys, of: machine, to: recipients)
    }

    // A TPM's state travels sealed, never as an earlier build left it plain. The disks' stamps are read before the
    // snapshot and after it: equal, they are the snapshot's.
    public func checkpoint(_ machine: VirtualMachineID, sequence: UInt64) async throws -> any RoamingCheckpointFiles {
        let indexes = indexes
        let before = await files.stamps(of: machine)
        let (configuration, snapshot, marked) = try await supervisor.takeCheckpoint(of: machine, sequence: sequence) {
            indexes.noteCheckpoint(of: machine, isExact: $0)
        }
        let after = await files.stamps(of: machine)
        let stamps = before == after ? after : nil
        let unchanged = await indexes.noteSnapshot(of: machine, stamps: stamps)
        let changes: DiskChanges? =
            if let marked { marked } else { await indexes.changes(standingFor: machine, stamps: stamps) }
        let opened: any OpenedRoamingSnapshot
        do {
            opened = try await files.open(snapshot.id, of: machine)
        } catch {
            await supervisor.discardCheckpoint(snapshot.id, of: machine, interrupted: false)
            throw error
        }
        var checkpoint = Checkpoint(
            supervisor: supervisor, machine: machine, taken: snapshot, opened: opened, files: opened.files,
            libtpmsProfile: configuration.hasTPM ? libtpmsProfile : nil, unchanged: unchanged, changes: changes)
        if let state = checkpoint.files[RoamingFileName.tpmState], TPMStateFile.version(of: state) != 2 {
            await checkpoint.discard()
            throw ServiceError.roaming(.tpmNotSealed(machine: configuration.name))
        }
        do {
            checkpoint.files[RoamingFileName.configuration] = try configuration.forImage().encoded()
        } catch {
            await checkpoint.discard()
            throw ServiceError.storageFailed(FailureReason(error))
        }
        return checkpoint
    }

    public func discardCheckpoint(_ snapshot: UUID, of machine: VirtualMachineID) async {
        await supervisor.discardCheckpoint(snapshot, of: machine, interrupted: true)
    }

    private struct Checkpoint: RoamingCheckpointFiles {
        let supervisor: VirtualMachineSupervisor
        let machine: VirtualMachineID
        let taken: SnapshotRecord
        let opened: any OpenedRoamingSnapshot
        var files: [String: Data]
        let libtpmsProfile: String?
        let unchanged: RoamingIndex?
        let changes: DiskChanges?

        var disks: [RoamingDiskSize] { opened.disks }
        var hardware: MachineHardware { taken.hardware }
        var snapshot: UUID { taken.id }

        func read(disk: String, at offset: UInt64, length: Int) async throws -> Data? {
            try await opened.read(disk: disk, at: offset, length: length)
        }

        func close() async {
            await opened.close()
        }

        func discard() async {
            await opened.close()
            await supervisor.discardCheckpoint(taken.id, of: machine, interrupted: false)
        }
    }

    // A new bundle arrives parked, under the name given or the manifest's, a Windows machine's with `sealedTPM` from the
    // start; one the library has gets `sealedTPM` before its state arrives, so a stop between never gives it a new
    // TPM (point 16).
    public func receive(_ arrival: RoamingArrival, into machine: VirtualMachineID?) async throws
        -> any RoamingReception
    {
        let disks = arrival.manifest.disks.map { RoamingDiskSize(name: $0.name, size: $0.size) }
        let configuration: MachineConfiguration
        let created = machine == nil
        if let machine {
            guard let found = await library.machine(id: machine) else { throw ServiceError.unknownMachine(machine) }
            configuration =
                found.hasTPM ? try await supervisor.updateRoaming(of: machine) { $0.sealedTPM = true } : found
        } else {
            var arrived = arrival.configuration.forImage()
            if let name = arrival.name {
                let names = try await library.names(name, hostName: nil, system: arrived.operatingSystem)
                arrived.name = names.name
                arrived.hostName = names.hostName
            }
            arrived.roaming = arrival.roaming
            arrived.sealedTPM = arrived.hasTPM ? true : nil
            let made = arrived
            try await supervisor.arriveParked(made) {
                try await files.createBundle(made, disks: disks, volume: arrival.volume)
            }
            configuration = made
        }
        let snapshot = try await library.newSnapshot(
            named: nil, origin: .received(sequence: arrival.manifest.sequence), hardware: arrival.manifest.hardware,
            includingMemory: false)
        let reception = Reception(
            supervisor: supervisor, indexes: indexes, machine: configuration.id, name: configuration.name,
            created: created, snapshot: snapshot, staged: nil, seedIndex: nil, travelled: arrival.configuration)
        do {
            var staged = reception
            staged.staged = try await files.stage(snapshot.id, of: configuration.id, disks: disks)
            if !created {
                staged.seedIndex = await indexes.index(
                    standingFor: configuration.id, stamps: await files.stamps(of: configuration.id))
            }
            return staged
        } catch {
            await reception.discard()
            throw error
        }
    }

    // A bundle it made goes with it when it is discarded, so that no empty parked machine stays behind.
    private struct Reception: RoamingReception {
        let supervisor: VirtualMachineSupervisor
        let indexes: RoamingIndexes
        let machine: VirtualMachineID
        let name: String
        let created: Bool
        let snapshot: SnapshotRecord
        var staged: (any StagedRoamingSnapshot)?
        var seedIndex: RoamingIndex?
        let travelled: MachineConfiguration

        private var received: any StagedRoamingSnapshot {
            get throws {
                guard let staged else { throw ServiceError.invalidInput("\(name)'s checkpoint isn't staged.") }
                return staged
            }
        }

        func seed(disk: String, at offset: UInt64, length: Int) async throws -> Data? {
            try await received.read(disk: disk, at: offset, length: length)
        }

        func write(_ data: Data, disk: String, at offset: UInt64) async throws {
            try await received.write(data, disk: disk, at: offset)
        }

        func zero(disk: String, at offset: UInt64, length: Int) async throws {
            try await received.zero(disk: disk, at: offset, length: length)
        }

        func setFile(_ name: String, _ data: Data) async throws {
            try await received.setFile(name, data)
        }

        func commit(sequence: UInt64, saveBefore: Bool) async throws {
            try await received.synchronize()
            let library = supervisor.library
            let (snapshot, machine) = (snapshot, machine)
            try await indexes.replaceDisks(of: machine) {
                _ = try await supervisor.receiveCheckpoint(
                    machine, snapshot: snapshot, saveBefore: saveBefore, travelled: travelled
                ) {
                    guard let configuration = await library.machine(id: machine) else {
                        throw ServiceError.unknownMachine(machine)
                    }
                    try await library.commitSnapshot(snapshot, of: configuration)
                }
            }
        }

        func discard() async {
            guard let configuration = await supervisor.library.machine(id: machine) else { return }
            if created {
                try? await supervisor.deleteMachine(named: configuration.name)
            } else {
                await supervisor.library.discardStagedSnapshot(snapshot, of: configuration)
            }
        }
    }

    public func park(_ machine: VirtualMachineID, roaming: MachineRoaming) async throws {
        try await supervisor.parkRoaming(machine, roaming: roaming)
    }

    public func index(of machine: VirtualMachineID) async throws -> RoamingIndex? {
        try await files.index(of: machine)
    }

    public func setIndex(_ index: RoamingIndex?, of machine: VirtualMachineID) async throws {
        try await indexes.setIndex(index, of: machine)
    }

    public func noteRun(_ machine: VirtualMachineID, marking chunkSize: Int?) async throws -> DiskChanges? {
        guard let chunkSize else {
            try await indexes.noteChange(of: machine)
            return nil
        }
        return try await indexes.noteStart(of: machine, chunkSize: chunkSize)
    }

    public func resealToStoreRecovery(_ used: StoreRecoveryRecipient) async throws -> RecoveryKeyResealing {
        try await library.resealToStoreRecovery(used)
    }

    public func note(_ event: VirtualMachineEvent.Kind, of machine: VirtualMachineID) async {
        await supervisor.noteRoaming(event, of: machine)
    }
}
