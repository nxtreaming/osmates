import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// A running Windows machine whose disk may stall it: the Snapshots window's alert takes the step again, forced, or shuts
// Windows down and starts the compaction (ADR-0053).
extension SnapshotsModelTests {
    func runningWindowsOnAStallingDisk() async throws -> (MachineConfiguration, SnapshotsModel) {
        let machine = MachineConfiguration(
            name: "dev", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "me"))
        try await store.update(machine)
        let layout = DiskLayout(extents: 812_345, compactedSize: 48 << 30)
        await store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 49_896 << 20), of: machine.id)
        await store.setLayout(layout, of: machine.id)
        try await eventually { try await supervisor.info(of: "dev").disk?.layout == layout }
        try await run(machine)
        let model = SnapshotsModel(
            machine: machine.id, service: service, jobs: jobs, files: files, quickLookFolder: Self.quickLookFolder,
            timing: SnapshotsModel.Timing(
                eventWait: .milliseconds(100), jobWait: .seconds(5), retry: .milliseconds(20),
                shutdownWait: .seconds(5)))
        #expect(await model.load())
        return (machine, model)
    }

    // A start's driver pass may take OSMates' own snapshot beside the person's.
    func names(_ model: SnapshotsModel) -> [String] {
        model.snapshots.map(\.record.name)
    }

    @Test func takesTheSnapshotAnywayOnceAsked() async throws {
        let (_, model) = try await runningWindowsOnAStallingDisk()

        await model.takeSnapshot(named: "before", includingMemory: false)

        let failure = try #require(model.failure)
        #expect(failure.action == .take && !names(model).contains("before"))
        let actions = model.actions(of: failure)
        #expect(
            actions == [
                .compactDisk(machine: "dev"),
                .goAheadWhileRunning(machine: "dev", .snapshot(name: "before", memory: false)),
            ])
        model.failure = nil

        await model.perform(actions[1])

        #expect(model.failure == nil && names(model).contains("before"))
    }

    @Test func deletesTheSnapshotAnywayOnceAsked() async throws {
        let (_, model) = try await runningWindowsOnAStallingDisk()
        let snapshot = try await supervisor.createSnapshot(
            of: "dev", named: "before", includingMemory: false, force: true)
        #expect(await model.load())

        await model.delete(snapshot)

        let failure = try #require(model.failure)
        #expect(failure.action == .delete && names(model).contains("before"))
        let anyway = try #require(model.actions(of: failure).last)
        #expect(anyway == .goAheadWhileRunning(machine: "dev", .deleteSnapshot(snapshot.id.uuidString)))
        model.failure = nil

        await model.perform(anyway)

        #expect(model.failure == nil && !names(model).contains("before"))
    }

    // The compaction starts only once Windows is off.
    @Test func shutsWindowsDownAndThenCompacts() async throws {
        let (machine, model) = try await runningWindowsOnAStallingDisk()
        await store.holdCompactions()

        let compacting = Task { await model.perform(.compactDisk(machine: "dev")) }
        try await eventually { control.stopCount == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await jobs.jobs().isEmpty)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(9)
        await compacting.value

        #expect(model.failure == nil)
        #expect(try await jobs.jobs().map(\.kind) == [.compactDisk])
        await store.releaseCompactions()
    }
}
