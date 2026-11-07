import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd checks the library volume's room before a start, a clone and a snapshot, the one a revert takes first too, on
// both engines, before it asks the worker, and after a revert's files, before the revert starts the machine (ADR-0073).
extension VirtualMachineSupervisorTests {
    static let short = LibraryVolume(name: "Macintosh HD", available: 40 << 30, free: 5 << 30)
    static func refusal(_ purpose: SpacePurpose) -> ServiceError {
        .insufficientSpace(needed: 6 << 30, available: 5 << 30, volume: "Macintosh HD", purpose: purpose)
    }

    @Test func refusesToStartWithoutRoom() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setVolume(Self.short)

        await #expect(throws: Self.refusal(.start)) { try await supervisor.startMachine(named: "dev") }
        #expect(launcher.launched.isEmpty)
        #expect(await store.rewrittenSeeds[machine.id] == nil, "refused before the seed is written")
    }

    // Tests run machines from spec files on small volumes of their own.
    @Test func startsASpecFileMachineWithoutACheck() async throws {
        let supervisor = makeSupervisor()
        await store.setVolume(Self.short)
        let spec = Fixtures.spec()

        _ = try await supervisor.start(spec)

        #expect(launcher.launched == [spec.id])
    }

    @Test func refusesACloneWithoutRoom() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        await store.setVolume(Self.short)

        await #expect(throws: Self.refusal(.clone)) {
            try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        }
        await #expect(throws: Self.refusal(.clone), "a throwaway run's clone too") {
            try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "run-1", isEphemeral: true))
        }
        #expect(try await supervisor.virtualMachines().map(\.name) == ["dev"])
    }

    @Test func refusesASnapshotWithoutRoom() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setVolume(Self.short)

        await #expect(throws: Self.refusal(.snapshot)) {
            try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: false)
        }
        #expect(await store.stagedSnapshots[machine.id]?.isEmpty ?? true)
    }

    // The worker is not asked: a running machine's snapshot holds its guest.
    @Test func checksBeforeTheWorkerIsAsked() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 2 << 30, free: 10 << 30))

        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: 3 << 30, available: 2 << 30, volume: "Macintosh HD", purpose: .memory)
        ) {
            try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: true)
        }
        #expect(control.snapshots.isEmpty)
    }

    // The checks after the files, without the snapshot a revert takes first.
    func revertingWithoutASnapshotFirst(_ supervisor: VirtualMachineSupervisor) async throws {
        var policy = SnapshotPolicy.standard
        policy.beforeReverting = false
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")
    }

    @Test func refusesARevertWhoseSnapshotFirstHasNoRoom() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        await store.setVolume(Self.short)

        await #expect(
            throws: ServiceError.snapshotFailed(
                "dev was not reverted, because its current state could not be saved first: "
                    + Self.refusal(.snapshot).description)
        ) {
            try await supervisor.revert("dev", to: "clean")
        }
        #expect(await store.reverts.isEmpty)
    }

    // After the files are swapped, so that what the machine wrote since the snapshot counts once the trash lets it go.
    @Test func checksARevertThatStartsOnceItHasReverted() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await revertingWithoutASnapshotFirst(supervisor)
        _ = try await runMachine(machine, in: supervisor)
        await store.setVolume(Self.short)

        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        while control.powerOffCount == 0 { await Task.yield() }
        launcher.exit(7)
        await #expect(throws: Self.refusal(.start)) { try await revert.value }

        #expect(await store.reverts.map(\.machine) == [machine.id])
        #expect(launcher.launched == [machine.id], "not started again")
    }

    @Test func startsAMemoryRevertOnceTheOldDiskLeavesTheTrash() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await revertingWithoutASnapshotFirst(supervisor)
        await store.setVolume(Self.short)
        await store.setDeletesUnderWay(freeing: LibraryVolume(name: "Macintosh HD", available: 40 << 30, free: 7 << 30))

        let result = try await supervisor.revert("dev", to: "warm")

        #expect(await store.reverts.map(\.machine) == [machine.id])
        #expect(await store.settledDeletes == 1)
        #expect(result.status.state == .starting && launcher.launched == [machine.id, machine.id])
    }

    @Test func revertsAStoppedMachineWithoutRoomToRun() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await revertingWithoutASnapshotFirst(supervisor)
        await store.setVolume(Self.short)

        let result = try await supervisor.revert("dev", to: "clean")

        #expect(result.status.state == .stopped, "it stays stopped, and takes no new room")
    }

    @Test func startsOnceTheTrashGivesItsSpaceBack() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setVolume(Self.short)
        await store.setDeletesUnderWay(freeing: LibraryVolume(name: "Macintosh HD", available: 40 << 30, free: 7 << 30))

        _ = try await supervisor.startMachine(named: "dev")

        #expect(await store.settledDeletes == 1)
        #expect(launcher.launched == [machine.id])
    }
}
