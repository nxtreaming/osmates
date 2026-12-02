import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// What a machine and its snapshots take, counted only when asked; one machine's failure stays in its row; no layout
// count while any worker holds the machine (ADR-0124 points 3 to 5).
extension VirtualMachineSupervisorTests {
    static func space(bundle: UInt64, snapshots: [UUID: UInt64] = [:]) -> MachineSpace {
        MachineSpace(
            bundle: SpaceUsage(logical: bundle * 2, allocated: bundle),
            snapshots: snapshots.map {
                SnapshotSpace(id: $0.key, usage: SpaceUsage(logical: $0.value, allocated: $0.value))
            })
    }

    @Test func listsSpaceOnlyWhenAsked() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setSpace(Self.space(bundle: 12 << 30), of: machine.id)

        #expect(try await supervisor.library().machines.first?.space == nil)
        #expect(await store.spaceReads == 0)

        let listed = try await supervisor.library(includingSpace: true).machines.first
        #expect(listed?.space == Self.space(bundle: 12 << 30))
    }

    @Test func describesSpaceOnlyWhenAsked() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await store.setSpace(Self.space(bundle: 12 << 30), of: machine.id)

        #expect(try await supervisor.info(of: "dev").space == nil)
        #expect(await store.spaceReads == 0)

        #expect(try await supervisor.info(of: "dev", includingSpace: true).space == Self.space(bundle: 12 << 30))
        #expect(await store.spaceReads == 1)
    }

    @Test func describesWhatTheBundleAndEachSnapshotTake() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let space = Self.space(bundle: 14 << 30, snapshots: [snapshot.id: 3 << 30])
        await store.setSpace(space, of: machine.id)

        let info = try await supervisor.info(of: "dev", includingSpace: true)

        #expect(info.space?.bundle.allocated == 14 << 30)
        #expect(info.space?.snapshot(snapshot.id)?.allocated == 3 << 30)
        #expect(info.space?.snapshotsTotal.allocated == 3 << 30)
        let details = try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false)
        #expect(details.first?.space == SpaceUsage(logical: 3 << 30, allocated: 3 << 30))
    }

    // A bundle whose space cannot be read is listed and described without it.
    @Test func oneUnreadableMachineLeavesTheListingWhole() async throws {
        let supervisor = makeSupervisor()
        let readable = try await createMachine("one", in: supervisor)
        _ = try await createMachine("two", in: supervisor)
        await store.setSpace(Self.space(bundle: 1 << 30), of: readable.id)

        let listing = try await supervisor.library(includingSpace: true)

        #expect(listing.machines.map(\.status.name) == ["one", "two"])
        #expect(listing.machines.map(\.space) == [Self.space(bundle: 1 << 30), nil])
        #expect(try await supervisor.info(of: "two", includingSpace: true).space == nil)
        #expect(try await supervisor.info(of: "one", includingSpace: true).space != nil)
    }

    // A worker of another build, or one that has not rejoined, holds the bundle: its disk is not read meanwhile.
    @Test func countsNoLayoutOfAMachineAnotherWorkerHolds() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let lock = library.machineLock(of: machine.id)
        bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)", machine: machine.id, name: "dev"), at: lock)

        _ = try await supervisor.info(of: "dev")
        try await Task.sleep(for: .milliseconds(200))
        #expect(await store.countings[machine.id] == nil)

        bundleLock.setHolder(Int32?.none, at: lock)
        _ = try await supervisor.info(of: "dev")
        try await eventually { await store.countings[machine.id] == 1 }
    }
}
