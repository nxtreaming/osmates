import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A snapshot, a clone or a snapshot's deletion of a running Windows machine whose disk may stall it is refused unless
// forced; a stopped machine, another system and a disk in fewer pieces go ahead (ADR-0053).
extension VirtualMachineSupervisorTests {
    static let stallingDisk = DiskUsage(size: 64 << 30, allocated: 49_896 << 20)
    static let stallingLayout = DiskLayout(extents: 812_345, compactedSize: 48 << 30)

    // Counted while stopped, as osmatesd counts after a stop, then running.
    func runningOnAStallingDisk(
        _ supervisor: VirtualMachineSupervisor, layout: DiskLayout = stallingLayout
    ) async throws -> MachineConfiguration {
        let machine = try await windowsMachine(supervisor)
        await store.setDiskUsage(Self.stallingDisk, of: machine.id)
        await store.setLayout(layout, of: machine.id)
        try await eventually { try await supervisor.info(of: "win").disk?.layout == layout }
        try await run(machine, in: supervisor, worker: 11)
        return machine
    }

    @Test func refusesASnapshotOfRunningWindowsOnAStallingDiskUnlessForced() async throws {
        let supervisor = makeSupervisor()
        _ = try await runningOnAStallingDisk(supervisor)
        let refusal = ServiceError.fragmentedDiskWhileRunning(
            machine: "win", extents: 812_345, step: .snapshot(name: "before", memory: false))

        await #expect(throws: refusal) {
            try await supervisor.createSnapshot(of: "win", named: "before", includingMemory: false)
        }
        await #expect(throws: refusal) {
            try await supervisor.createSnapshot(of: "win", named: "before", includingMemory: false, by: "agent")
        }
        #expect(try await supervisor.snapshots(of: "win", includingReclaimableBytes: false).isEmpty)

        let taken = try await supervisor.createSnapshot(of: "win", named: "before", includingMemory: false, force: true)
        #expect(taken.name == "before")
    }

    @Test func refusesACloneOfRunningWindowsOnAStallingDiskUnlessForced() async throws {
        let supervisor = makeSupervisor()
        _ = try await runningOnAStallingDisk(supervisor)

        let refusal = ServiceError.fragmentedDiskWhileRunning(
            machine: "win", extents: 812_345, step: .clone(name: "copy"))
        await #expect(throws: refusal) {
            try await supervisor.cloneMachine(CloneRequest(source: "win", name: "copy"))
        }
        #expect(try await supervisor.library().machines.allSatisfy { $0.status.name != "copy" })

        _ = try await supervisor.cloneMachine(CloneRequest(source: "win", name: "copy", force: true))
        // A snapshot's files are no running disk.
        _ = try await supervisor.createSnapshot(of: "win", named: "kept", includingMemory: false, force: true)
        _ = try await supervisor.cloneMachine(CloneRequest(source: "win", snapshot: "kept", name: "from kept"))
    }

    @Test func refusesASnapshotsDeletionOfRunningWindowsOnAStallingDiskUnlessForced() async throws {
        let supervisor = makeSupervisor()
        _ = try await runningOnAStallingDisk(supervisor)
        _ = try await supervisor.createSnapshot(of: "win", named: "before", includingMemory: false, force: true)

        await #expect(
            throws: ServiceError.fragmentedDiskWhileRunning(
                machine: "win", extents: 812_345, step: .deleteSnapshot("before"))
        ) {
            try await supervisor.deleteSnapshot("before", of: "win")
        }
        #expect(try await supervisor.snapshots(of: "win", includingReclaimableBytes: false).count == 1)

        try await supervisor.deleteSnapshot("before", of: "win", force: true)
        #expect(try await supervisor.snapshots(of: "win", includingReclaimableBytes: false).isEmpty)
    }

    // 295,835 extents are fragmented by `vm info`'s measure and short of a stall's (ADR-0053).
    @Test func goesAheadOnADiskInFewerPieces() async throws {
        let supervisor = makeSupervisor()
        _ = try await runningOnAStallingDisk(supervisor, layout: Self.windevLayout)

        _ = try await supervisor.createSnapshot(of: "win", named: "before", includingMemory: false)
        _ = try await supervisor.cloneMachine(CloneRequest(source: "win", name: "copy"))
        try await supervisor.deleteSnapshot("before", of: "win")
    }

    @Test func goesAheadWhileWindowsIsStopped() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        await store.setDiskUsage(Self.stallingDisk, of: machine.id)
        await store.setLayout(Self.stallingLayout, of: machine.id)
        try await eventually { try await supervisor.info(of: "win").disk?.layout == Self.stallingLayout }

        _ = try await supervisor.createSnapshot(of: "win", named: "before", includingMemory: false)
        _ = try await supervisor.cloneMachine(CloneRequest(source: "win", name: "copy"))
        try await supervisor.deleteSnapshot("before", of: "win")
    }

    @Test func goesAheadForAnotherSystem() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setDiskUsage(Self.stallingDisk, of: machine.id)
        await store.setLayout(Self.stallingLayout, of: machine.id)
        try await eventually { try await supervisor.info(of: "dev").disk?.layout == Self.stallingLayout }
        _ = try await runMachine(machine, in: supervisor)

        _ = try await supervisor.createSnapshot(of: "dev", named: "before", includingMemory: false)
        try await supervisor.deleteSnapshot("before", of: "dev")
    }

    // Its words name no command, and its actions are the person's compaction and the step again, forced.
    @Test func offersACompactionAndTheStepForced() {
        let explanation = ServiceError.fragmentedDiskWhileRunning(
            machine: "win", extents: 812_345, step: .snapshot(name: nil, memory: true)
        ).explanation
        #expect(
            explanation.problem.description
                == "A snapshot of win while Windows runs can stall it: its disk image is in 812,345 pieces on the "
                + "Mac. After about 40 seconds Windows reports read errors, and it can stop with a blue screen.")
        #expect(explanation.suggestion == "Shut it down and compact its disk first, or go ahead anyway.")
        #expect(
            explanation.actions == [
                .compactDisk(machine: "win"), .goAheadWhileRunning(machine: "win", .snapshot(name: nil, memory: true)),
            ])
        #expect(explanation.code == "fragmentedDiskWhileRunning" && explanation.kind == .temporary)
    }
}
