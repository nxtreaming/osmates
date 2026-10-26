import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A stopped machine's disk grows as a job that holds the machine, and its guest's step at the next start is recorded
// with it (ADR-0088).
extension VirtualMachineSupervisorTests {
    static let grownDisk: UInt64 = 12 << 30

    // A growth of `dev` that waits until the store's growths are released.
    func growing(_ supervisor: VirtualMachineSupervisor, job: JobID = JobID()) async throws
        -> (MachineConfiguration, Task<DiskGrowthResult, any Error>)
    {
        let machine = try await createMachine(in: supervisor)
        await store.holdGrowths()
        let growth = Task { try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: job) { _ in } }
        try await eventually { await store.heldGrowthCount == 1 }
        return (machine, growth)
    }

    @Test func growsAStoppedMachinesDiskOnEitherEngine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let job = JobID()

        let result = try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: job) { _ in }

        #expect(result.before == 8 << 30 && result.after == Self.grownDisk && !result.askedGuestAgain)
        let info = try await supervisor.info(of: "dev")
        #expect(info.configuration?.diskSize == Self.grownDisk)
        #expect(info.configuration?.partitionGrowth == .pending(Self.grownDisk))
        let growthKinds: [VirtualMachineEvent.Kind] = [
            .diskGrowthStarted(job: job), .diskGrown(size: Self.grownDisk), .diskGrowthEnded,
        ]
        let kinds = try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).map(\.kind)
        #expect(kinds.filter(growthKinds.contains) == growthKinds)
        #expect(VirtualMachineEvent.Kind.diskGrown(size: Self.grownDisk).description == "its disk grew to 12 GiB")

        let windows = try await windowsMachine(supervisor)
        _ = try await supervisor.growDisk(named: windows.name, to: 72 << 30, job: JobID()) { _ in }
        #expect(try await supervisor.info(of: windows.name).configuration?.diskSize == 72 << 30)
    }

    @Test func refusesARunningOrPausedMachineOnEitherEngine() async throws {
        let supervisor = makeSupervisor()
        let windows = try await windowsMachine(supervisor)
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        let refusal = ServiceError.diskGrowsWhileStopped("dev")

        await #expect(throws: refusal) {
            try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: JobID()) { _ in }
        }
        try await supervisor.report(.paused, detail: "the person paused it", for: machine.id)
        await #expect(throws: refusal) {
            try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: JobID()) { _ in }
        }
        #expect(refusal.description == "Shut down dev first: a disk grows only while its machine is stopped.")

        try await run(windows, in: supervisor, worker: 11)
        await #expect(throws: ServiceError.diskGrowsWhileStopped(windows.name)) {
            try await supervisor.growDisk(named: windows.name, to: 72 << 30, job: JobID()) { _ in }
        }
        #expect(await store.growths.isEmpty)
    }

    // Its saved memory holds the disk it was saved with, so it resumes and shuts down first, or its memory goes
    // (ADR-0064).
    @Test func refusesASuspendedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let other = try await createMachine("other", in: supervisor)
        await store.suspend(machine.id, Self.suspension)
        await store.suspendUnreadably(other.id, because: "suspension.json has no key bytes")

        await #expect(throws: ServiceError.machineSuspended("dev")) {
            try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: JobID()) { _ in }
        }
        let unreadable = await #expect(throws: ServiceError.self) {
            try await supervisor.growDisk(named: "other", to: Self.grownDisk, job: JobID()) { _ in }
        }
        #expect(unreadable.map { if case .suspensionUnreadable("other", _) = $0 { true } else { false } } == true)
        #expect(await store.growths.isEmpty)
        let kinds = try await supervisor.events(after: nil, of: nil, waiting: .zero).map(\.kind)
        #expect(!kinds.contains { if case .diskGrowthStarted = $0 { true } else { false } })
        let refusal = ServiceError.machineSuspended("dev").description
        #expect(refusal.contains("`osmates vm start dev`") && refusal.contains("`osmates vm stop dev --discard`"))
    }

    @Test func refusesOtherWorkWhileTheDiskGrows() async throws {
        let supervisor = makeSupervisor()
        let job = JobID()
        _ = try await createMachine("other", in: supervisor)
        let (machine, growth) = try await growing(supervisor, job: job)
        let refusal = ServiceError.diskBeingGrown("dev", job: job)

        await #expect(throws: refusal) { try await supervisor.startMachine(named: "dev") }
        await #expect(throws: refusal) {
            try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        }
        await #expect(throws: refusal) {
            try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: false)
        }
        await #expect(throws: refusal) { try await supervisor.revert("dev", to: "clean") }
        await #expect(throws: refusal) { try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in } }
        await #expect(throws: refusal) { try await supervisor.deleteMachine(named: "dev") }
        await #expect(throws: refusal) { try await supervisor.change(.cpuCount(4), of: "dev") }
        await #expect(throws: refusal) {
            try await supervisor.growDisk(named: "dev", to: 16 << 30, job: JobID()) { _ in }
        }
        #expect(launcher.launched.isEmpty)
        #expect(try await supervisor.info(of: "dev").diskGrowth == job)
        #expect(refusal.description == "dev's disk is growing (job \(job)); wait for it or cancel it.")
        // Another machine is not held.
        _ = try await supervisor.cloneMachine(CloneRequest(source: "other", name: "copy"))

        await store.releaseGrowths()
        _ = try await growth.value
        #expect(try await supervisor.info(of: "dev").diskGrowth == nil)
        _ = try await supervisor.startMachine(named: "dev")
        #expect(launcher.launched.contains(machine.id))
    }

    @Test func refusesToGrowWhileTheDiskIsCompacted() async throws {
        let supervisor = makeSupervisor()
        let job = JobID()
        let (_, compaction) = try await compacting(supervisor, job: job)

        await #expect(throws: ServiceError.diskBeingCompacted("dev", job: job)) {
            try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: JobID()) { _ in }
        }
        await store.releaseCompactions()
        _ = try await compaction.value
        #expect(await store.growths.isEmpty)
    }

    // The worker's run carries the pending growth, and its outcome is recorded with the machine.
    @Test func recordsTheGuestsStep() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: JobID()) { _ in }

        let assignment = try await runMachine(machine, in: supervisor)
        #expect(assignment.spec.partitionGrowth == Self.grownDisk)
        try await supervisor.record(.partitionGrowthWaits(reason: "cloud-init has not finished"), for: machine.id)
        #expect(
            try await supervisor.info(of: "dev").configuration?.partitionGrowth
                == PartitionGrowth(diskSize: Self.grownDisk, problem: "cloud-init has not finished"))
        try await supervisor.record(.partitionGrown(volume: "/", size: 11 << 30, free: 9 << 30), for: machine.id)

        #expect(try await supervisor.info(of: "dev").configuration?.partitionGrowth == nil)
        let kinds = try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).map(\.kind)
        #expect(kinds.last == .partitionGrown(volume: "/", size: 11 << 30, free: 9 << 30))
    }

    // A tool that fails is tried at the next starts, three times in all; a guest that cannot grow stops at once.
    @Test func stopsRetryingAfterTheThirdToolFailure() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: JobID()) { _ in }
        var retries: [Bool] = []
        for worker in Int32(7)...9 {
            _ = try await runMachine(machine, in: supervisor, worker: worker)
            try await supervisor.record(
                .partitionGrowthFailed(reason: "growpart exited with 2", retries: true), for: machine.id)
            let kinds = try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).map(\.kind)
            if case .partitionGrowthFailed(_, let retrying) = kinds.last {
                retries.append(retrying)
            }
            try await supervisor.report(.stopped, detail: nil, for: machine.id)
            launcher.exit(worker)
        }

        #expect(retries == [true, true, false])
        let growth = try await supervisor.info(of: "dev").configuration?.partitionGrowth
        #expect(growth?.retries == false && growth?.failures == 3 && growth?.problem == "growpart exited with 2")
        #expect(try await runMachine(machine, in: supervisor, worker: 10).spec.partitionGrowth == nil)
    }

    @Test func keepsWhyTheGuestCannotGrow() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: JobID()) { _ in }
        _ = try await runMachine(machine, in: supervisor)

        let reason =
            "the root file system is on device-mapper, as LVM or encryption puts it, which the agent does not grow"
        try await supervisor.record(.partitionGrowthFailed(reason: reason, retries: false), for: machine.id)

        let growth = try await supervisor.info(of: "dev").configuration?.partitionGrowth
        #expect(growth == PartitionGrowth(diskSize: Self.grownDisk, problem: reason, retries: false))
    }

    // A snapshot keeps the size it was taken with and the growth its guest had yet to make.
    @Test func aCloneOrARevertOfASnapshotGivesBackItsSize() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "before", includingMemory: false)
        _ = try await supervisor.growDisk(named: "dev", to: Self.grownDisk, job: JobID()) { _ in }
        let pending = try await supervisor.createSnapshot(of: "dev", named: "pending", includingMemory: false)
        #expect(pending.partitionGrowth == .pending(Self.grownDisk))

        let clone = try await supervisor.cloneMachine(CloneRequest(source: "dev", snapshot: "before", name: "copy"))
        #expect(clone.diskSize == 8 << 30 && clone.partitionGrowth == nil)
        let pendingClone = try await supervisor.cloneMachine(
            CloneRequest(source: "dev", snapshot: "pending", name: "later"))
        #expect(pendingClone.diskSize == Self.grownDisk && pendingClone.partitionGrowth == .pending(Self.grownDisk))
        let current = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "now"))
        #expect(current.diskSize == Self.grownDisk && current.partitionGrowth == .pending(Self.grownDisk))

        _ = try await supervisor.revert("dev", to: "before")
        let reverted = try await supervisor.info(of: "dev").configuration
        #expect(reverted?.diskSize == 8 << 30 && reverted?.partitionGrowth == nil)
        _ = try await supervisor.revert("dev", to: "pending")
        let again = try await supervisor.info(of: "dev").configuration
        #expect(again?.diskSize == Self.grownDisk && again?.partitionGrowth == .pending(Self.grownDisk))
    }
}
