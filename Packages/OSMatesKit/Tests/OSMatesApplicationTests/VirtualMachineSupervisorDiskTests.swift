import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A disk image in many pieces: counted off the request path, shown, and compacted while nothing else touches the
// machine (ADR-0053).
extension VirtualMachineSupervisorTests {
    static let windevDisk = DiskUsage(size: 64 << 30, allocated: 49_896 << 20)
    static let windevLayout = DiskLayout(extents: 295_835, compactedSize: 48 << 30)

    // Up to 30 seconds, so that a loaded host passes too; the suite's limit ends a wait for what never comes.
    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    // A compaction of `dev` that waits until the store's compactions are released.
    func compacting(_ supervisor: VirtualMachineSupervisor, job: JobID = JobID()) async throws
        -> (MachineConfiguration, Task<DiskCompaction, any Error>)
    {
        let machine = try await createMachine(in: supervisor)
        await store.holdCompactions()
        let compaction = Task { try await supervisor.compactDisk(named: "dev", job: job) { _ in } }
        try await eventually { await store.compactions == [machine.id] }
        return (machine, compaction)
    }

    @Test func refusesToStartWhileCompacting() async throws {
        let supervisor = makeSupervisor()
        let job = JobID()
        let (machine, compaction) = try await compacting(supervisor, job: job)

        await #expect(throws: ServiceError.diskBeingCompacted("dev", job: job)) {
            try await supervisor.startMachine(named: "dev")
        }
        #expect(launcher.launched.isEmpty)
        #expect(await store.rewrittenSeeds[machine.id] == nil, "the bundle being compacted is not written")

        await store.releaseCompactions()
        #expect(try await compaction.value.extentsAfter == 60_000)
        _ = try await supervisor.startMachine(named: "dev")
        #expect(launcher.launched == [machine.id])
    }

    @Test func refusesToCloneSnapshotRevertOrDeleteACompactingMachine() async throws {
        let supervisor = makeSupervisor()
        let job = JobID()
        _ = try await createMachine("other", in: supervisor)
        let (machine, compaction) = try await compacting(supervisor, job: job)
        let refusal = ServiceError.diskBeingCompacted("dev", job: job)

        await #expect(throws: refusal) {
            try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        }
        await #expect(throws: refusal) {
            try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: false)
        }
        await #expect(throws: refusal) { try await supervisor.revert("dev", to: "clean") }
        await #expect(throws: refusal) { try await supervisor.deleteMachine(named: "dev") }
        await #expect(throws: refusal) { try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in } }
        await #expect(throws: refusal) {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        }
        #expect(await store.compactions == [machine.id])
        // Another machine is not held.
        _ = try await supervisor.cloneMachine(CloneRequest(source: "other", name: "copy"))

        await store.releaseCompactions()
        _ = try await compaction.value
        try await supervisor.deleteMachine(named: "dev")
    }

    @Test func refusesToCompactARunningMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)

        await #expect(throws: ServiceError.compactingRunningMachine("dev")) {
            try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in }
        }
        #expect(await store.compactions.isEmpty)
        #expect(
            ServiceError.compactingRunningMachine("dev").description
                == "dev runs, and a disk is compacted only while its machine is stopped. Shut it down first.")
    }

    // A compaction that read the disk before the revert swapped it would swap the old disk back over it.
    @Test func refusesToCompactOrTouchAMachineBeingReverted() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        await store.holdReverts()
        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        try await eventually { await store.heldRevertCount == 1 }
        let refusal = ServiceError.machineBeingReverted("dev")

        await #expect(throws: refusal) { try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in } }
        await #expect(throws: refusal) { try await supervisor.startMachine(named: "dev") }
        await #expect(throws: refusal) {
            try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        }
        await #expect(throws: refusal) {
            try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: false)
        }
        await #expect(throws: refusal) { try await supervisor.revert("dev", to: "clean") }
        await #expect(throws: refusal) { try await supervisor.deleteMachine(named: "dev") }
        await #expect(throws: refusal) {
            _ = try await supervisor.sshEndpoint(of: "dev", user: nil, renewHostKey: false)
        }
        #expect(await store.compactions.isEmpty)
        #expect(launcher.launched.isEmpty)

        await store.releaseReverts()
        #expect(try await revert.value.status.state == .stopped)
        #expect(await store.reverts.map(\.machine) == [machine.id])
        _ = try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in }
        #expect(await store.compactions == [machine.id])
    }

    // A running machine's revert turns it off first; nothing compacts the disk between the stop and the revert, and the
    // revert's own start goes ahead.
    @Test func refusesToCompactBetweenARevertsStopAndTheRevert() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        _ = try await runMachine(machine, in: supervisor)
        await store.holdReverts()
        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        try await eventually { control.powerOffCount == 1 }
        launcher.exit(7)
        try await eventually { await store.heldRevertCount == 1 }

        await #expect(throws: ServiceError.machineBeingReverted("dev")) {
            try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in }
        }
        await store.releaseReverts()
        #expect(try await revert.value.status.state == .starting)
        #expect(launcher.launched == [machine.id, machine.id])
        #expect(await store.compactions.isEmpty)
    }

    // Clients that did not start the job see it in the listing and the machine's info, and an event says when it
    // starts and ends.
    @Test func listsACompactionWithItsJob() async throws {
        let supervisor = makeSupervisor()
        let job = JobID()
        let (machine, compaction) = try await compacting(supervisor, job: job)

        #expect(try await supervisor.library().machines.first { $0.id == machine.id }?.compaction == job)
        #expect(try await supervisor.info(of: "dev").compaction == job)
        await store.releaseCompactions()
        _ = try await compaction.value

        #expect(try await supervisor.library().machines.first { $0.id == machine.id }?.compaction == nil)
        #expect(try await supervisor.info(of: "dev").compaction == nil)
        let kinds = try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).map(\.kind)
        #expect(kinds.suffix(2) == [.compactionStarted(job: job), .compactionEnded])
    }

    @Test func refusesToCompactWithoutRoom() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setLayout(Self.windevLayout, of: machine.id)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 40 << 30, free: 40 << 30))

        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: (48 << 30) + (1 << 30), available: 40 << 30, volume: "Macintosh HD", purpose: .compaction)
        ) {
            try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in }
        }
        #expect(await store.compactions.isEmpty)
    }

    // A delete that is still giving its space back is waited for before the compaction is refused.
    @Test func waitsForDeletesBeforeRefusingACompaction() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setLayout(Self.windevLayout, of: machine.id)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 40 << 30, free: 40 << 30))
        await store.setDeletesUnderWay(
            freeing: LibraryVolume(name: "Macintosh HD", available: 90 << 30, free: 90 << 30))

        let compaction = try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in }

        #expect(await store.settledDeletes == 1)
        #expect(await store.compactions == [machine.id])
        #expect(compaction.extentsBefore == 295_835 && compaction.extentsAfter == 60_000)
    }

    @Test func showsAFragmentedDisk() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setDiskUsage(Self.windevDisk, of: machine.id)
        await store.setLayout(Self.windevLayout, of: machine.id)

        try await eventually { try await supervisor.info(of: "dev").disk?.layout == Self.windevLayout }

        let disk = try #require(try await supervisor.info(of: "dev").disk)
        #expect(disk.size == 64 << 30 && disk.allocated == 49_896 << 20)
        #expect(disk.isFragmented)
        #expect(disk.volumeAvailable == 1 << 40, "the library volume's room")
    }

    // A library machine's, stopped or running; a machine from a spec file has none (ADR-0075).
    @Test func showsWhatALibraryDiskTakes() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setDiskUsage(Self.windevDisk, of: machine.id)

        #expect(try await supervisor.info(of: "dev").disk?.allocated == 49_896 << 20)
        _ = try await runMachine(machine, in: supervisor)
        await store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 12 << 30), of: machine.id)
        let running = try await supervisor.info(of: "dev")
        #expect(running.status.state == .running)
        #expect(running.disk?.size == 64 << 30 && running.disk?.allocated == 12 << 30)

        let spec = Fixtures.spec(name: "uefi-ids")
        _ = try await supervisor.start(spec)
        #expect(try await supervisor.info(of: "uefi-ids").disk == nil)
    }

    @Test func countsTheLayoutAfterAStop() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setDiskUsage(Self.windevDisk, of: machine.id)
        _ = try await runMachine(machine, in: supervisor)
        let counted = DiskLayout(extents: 1_000, compactedSize: 1 << 30)
        await store.setLayout(counted, of: machine.id)
        _ = try await supervisor.info(of: "dev")
        #expect(await store.countings[machine.id] == nil, "a running machine is not counted")

        try await supervisor.report(.stopped, detail: nil, for: machine.id)

        try await eventually { await store.countings[machine.id] == 1 }
        try await eventually { try await supervisor.info(of: "dev").disk?.layout == counted }
    }

    @Test func countsOnceForAStoppedMachinesFirstInfo() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setDiskUsage(Self.windevDisk, of: machine.id)
        let counted = DiskLayout(extents: 1_000, compactedSize: 1 << 30)
        await store.setLayout(counted, of: machine.id)
        await store.holdCountings()

        _ = try await supervisor.info(of: "dev")
        _ = try await supervisor.info(of: "dev")
        try await eventually { await store.countings[machine.id] == 1 }
        await store.releaseCountings()
        try await eventually { try await supervisor.info(of: "dev").disk?.layout == counted }
        _ = try await supervisor.info(of: "dev")

        #expect(await store.countings[machine.id] == 1)
    }

    // The library asks for the machine's info again on an event that names it.
    @Test func saysWhenACountLands() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setLayout(Self.windevLayout, of: machine.id)

        _ = try await supervisor.info(of: "dev")

        try await eventually {
            try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).last?.kind
                == .diskCounted(extents: 295_835)
        }
        #expect(
            VirtualMachineEvent.Kind.diskCounted(extents: 295_835).description == "its disk image is in 295835 pieces")
    }

    @Test func neverCountsOnTheInfoPath() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setDiskUsage(Self.windevDisk, of: machine.id)
        await store.setLayout(Self.windevLayout, of: machine.id)
        await store.holdCountings()

        let started = ContinuousClock.now
        let info = try await supervisor.info(of: "dev")

        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(info.disk?.layout == nil, "not counted yet")
        await store.releaseCountings()
    }

    // A count that began on the disk a revert replaced is not shown for the new one.
    @Test func dropsACountOfTheDiskBeforeARevert() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        await store.setDiskUsage(Self.windevDisk, of: machine.id)
        await store.setLayout(Self.windevLayout, of: machine.id)
        await store.holdCountings()
        _ = try await supervisor.info(of: "dev")
        try await eventually { await store.countings[machine.id] == 1 }

        let reverted = DiskLayout(extents: 2_000, compactedSize: 4 << 30)
        await store.setLayout(reverted, of: machine.id)
        _ = try await supervisor.revert("dev", to: "clean")
        try await eventually { await store.countings[machine.id] == 2 }
        await store.releaseCountings()

        try await eventually { try await supervisor.info(of: "dev").disk?.layout == reverted }
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await supervisor.info(of: "dev").disk?.layout == reverted)
    }

    // A throwaway clone is gone before anyone asks, and leaves nothing behind.
    @Test func neverCountsAThrowawayClone() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        let clone = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "scratch", isEphemeral: true))
        try await run(clone, in: supervisor, worker: 8)

        try await supervisor.report(.stopped, detail: nil, for: clone.id)
        launcher.exit(8)

        try await eventually { await store.configurations[clone.id] == nil }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await store.countings[clone.id] == nil)
    }

    @Test func countsTheCompactedDisk() async throws {
        let supervisor = makeSupervisor()
        let (machine, compaction) = try await compacting(supervisor)
        await store.setDiskUsage(Self.windevDisk, of: machine.id)

        await store.releaseCompactions()
        _ = try await compaction.value

        let disk = try await supervisor.info(of: "dev").disk
        #expect(disk?.layout == DiskLayout(extents: 60_000, compactedSize: 50 << 30))
        #expect(disk?.isFragmented == false)
    }
}
