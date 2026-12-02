import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The shares of a Virtualization.framework machine: set before it starts or resumes, mounted by the agent at the mount
// point again for each new set, and the Mac's changes replayed there (ADR-0082).
extension VirtualMachineRunnerTests {
    func mountingMachine(
        shares: [SharedFolder], savedState: URL? = nil, watcher: FakeFolderWatcher = FakeFolderWatcher(),
        files: FakeHostFileSystem = FakeHostFileSystem()
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        var spec = spec
        spec.guestSystem = .linux
        spec.shares = shares
        spec.savedState = savedState.map(SavedStateSource.snapshot)
        spec.savedNetworkPath = .direct
        let assignment = MachineAssignment(spec: spec, protectedFolders: Self.protected)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(heartbeatInterval: .milliseconds(20)),
            guestAgents: .success(FakeGuestAgent.packages),
            shareEvents: ShareEventReplay.Host(watcher: watcher, files: files))
        engine.prepareGuest = { guest in
            guest.shareMountPoint = SharePaths.linuxRoot
        }
        let made = engine.machines.count
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.dropFirst(made).first)
        return (runner, machine, run, coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func setsTheSharesBeforeTheMachineStartsOrResumes() async throws {
        let (_, started, run, _) = try await mountingMachine(shares: [Self.work])
        #expect(started.steps.prefix(2) == ["shares", "start"])
        started.finish(with: .stopped)
        await run.value

        let (_, restored, again, _) = try await mountingMachine(
            shares: [Self.work], savedState: URL(filePath: "/machine/snapshot"))
        #expect(restored.steps.prefix(2) == ["shares", "restore"])
        restored.finish(with: .stopped)
        await again.value
    }

    @Test(.timeLimit(.minutes(1))) func theAgentMountsEachNewSetOfShares() async throws {
        let (runner, machine, run, coordinator) = try await mountingMachine(shares: [Self.work])
        try await eventually { machine.guest.shareMounts.count == 1 }
        #expect(machine.guest.shareMounts.first?.generation == ShareGeneration.of([Self.work]))
        try await eventually {
            coordinator.events.contains(.sharesMounted(root: SharePaths.linuxRoot, remounted: false))
        }
        #expect(await runner.shares().first?.guestPath == "/mnt/osmates/work")

        try await runner.apply(.share(Self.docs))
        try await eventually { machine.guest.shareMounts.count == 2 }
        #expect(machine.guest.shareMounts.last?.generation == ShareGeneration.of([Self.work, Self.docs]))

        // Another folder under the same name is another set.
        let moved = SharedFolder(name: "work", folder: URL(filePath: "/Users/me/elsewhere"))
        try await runner.apply(.share(moved))
        try await eventually { machine.guest.shareMounts.count == 3 }
        #expect(machine.guest.shareMounts.last?.generation == ShareGeneration.of([moved, Self.docs]))
        #expect(machine.guest.shareMounts.last?.generation != machine.guest.shareMounts[1].generation)

        let mount = try await runner.remountShares()
        #expect(mount.remounted && machine.guest.shareMounts.last?.force == true)
        machine.finish(with: .stopped)
        await run.value
    }

    // A share the agent did not mount has no path in the guest, and vm info says why (ADR-0082 point 2).
    @Test(.timeLimit(.minutes(1))) func aMountThatFailsLeavesTheNewShareUnmounted() async throws {
        let (runner, machine, run, coordinator) = try await mountingMachine(shares: [Self.work])
        try await eventually { await runner.shares().first?.guestPath != nil }
        let busy = "cannot mount the shares again while something in the guest uses /mnt/osmates"
        machine.guest.shareMountRefusal = ServiceError.guestRequestFailed(busy)

        try await runner.apply(.share(Self.docs))

        try await eventually {
            coordinator.events.contains { if case .sharesNotMounted = $0 { true } else { false } }
        }
        let shares = await runner.shares()
        #expect(shares.first { $0.share.name == "work" }?.guestPath == "/mnt/osmates/work")
        let docs = try #require(shares.first { $0.share.name == "docs" })
        #expect(docs.guestPath == nil && docs.unmounted?.contains("something in the guest uses") == true)
        await #expect(throws: ServiceError.self) { _ = try await runner.remountShares() }

        machine.guest.shareMountRefusal = nil
        _ = try await runner.remountShares()
        #expect(await runner.shares().allSatisfy { $0.guestPath != nil && $0.unmounted == nil })
        machine.finish(with: .stopped)
        await run.value
    }

    // A shell's folder on one share keeps the mount in use; the mount lists the next share, which is mounted there and
    // replayed, and only a forced remount is refused (ADR-0082 point 2).
    @Test(.timeLimit(.minutes(1))) func aMountInUseTakesTheNewShare() async throws {
        let watcher = FakeFolderWatcher()
        let files = FakeHostFileSystem()
        files[file: "/Users/me/notes/a.md"] = Data("a".utf8)
        files.setModified("/Users/me/notes/a.md", seconds: 1_800_000_000, nanoseconds: 7)
        let (runner, machine, run, coordinator) = try await mountingMachine(
            shares: [Self.work], watcher: watcher, files: files)
        try await eventually { await runner.shares().first?.guestPath != nil }
        machine.guest.shareMountInUse = true
        let notes = SharedFolder(name: "notes", folder: URL(filePath: "/Users/me/notes"))

        try await runner.apply(.share(notes))

        try await eventually { machine.guest.shareMounts.count == 2 }
        let mount = try #require(machine.guest.shareMounts.last)
        #expect(Set(mount.names) == ["work", "notes"] && !mount.force)
        try await eventually {
            await runner.shares().first { $0.share.name == "notes" }?.guestPath == "/mnt/osmates/notes"
        }
        #expect(await runner.shares().allSatisfy { $0.unmounted == nil })
        try await eventually { watcher.openWatches.contains { $0.folders.contains("/Users/me/notes") } }
        watcher.send([FolderChange(path: "/Users/me/notes/a.md")])
        try await eventually { !machine.guest.replays.isEmpty }
        #expect(
            machine.guest.replays.first == [
                ShareReplay(path: "/mnt/osmates/notes/a.md", seconds: 1_800_000_000, nanoseconds: 7)
            ])
        #expect(!coordinator.events.contains { if case .sharesNotMounted = $0 { true } else { false } })

        await #expect(throws: ServiceError.self) { _ = try await runner.remountShares() }
        #expect(await runner.shares().allSatisfy { $0.guestPath != nil })
        machine.finish(with: .stopped)
        await run.value
    }

    // Virtualization.framework writes the guest's changes from a process of Apple's, so the watch takes the worker's
    // own writes too; read-only shares are watched in Linux for their pages.
    @Test(.timeLimit(.minutes(1))) func replaysTheMacsChangesOnceTheSharesAreMounted() async throws {
        let watcher = FakeFolderWatcher()
        let files = FakeHostFileSystem()
        files[file: "/Users/me/work/a.c"] = Data("a".utf8)
        files.setModified("/Users/me/work/a.c", seconds: 1_800_000_000, nanoseconds: 5)
        let (_, machine, run, _) = try await mountingMachine(
            shares: [Self.work, Self.docs], watcher: watcher, files: files)
        try await eventually { !watcher.openWatches.isEmpty }
        let watch = try #require(watcher.openWatches.last)
        #expect(Set(watch.folders) == ["/Users/me/work", "/Users/me/docs"] && !watch.ignoringSelf)
        #expect(watch.latency == .milliseconds(100))

        watcher.send([FolderChange(path: "/Users/me/work/a.c")])
        try await eventually { !machine.guest.replays.isEmpty }
        #expect(
            machine.guest.replays.first == [
                ShareReplay(path: "/mnt/osmates/work/a.c", seconds: 1_800_000_000, nanoseconds: 5)
            ])
        machine.finish(with: .stopped)
        await run.value
        try await eventually { watcher.openWatches.isEmpty }
    }
}
