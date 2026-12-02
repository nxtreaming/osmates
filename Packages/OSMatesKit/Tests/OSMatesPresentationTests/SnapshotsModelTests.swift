import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Snapshots view's model over the real supervisor and job queue with fakes (ADR-0079, ADR-0155 point 10).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SnapshotsModelTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let processes = FakeProcessMonitor(running: [4242])
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let service: ForwardingService
    let files = FakeHostFileSystem()
    static let quickLookFolder = URL(filePath: "/tmp/OSMates/Snapshot Screens", directoryHint: .isDirectory)

    init() {
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes,
            processIdentifier: 1, version: "1", timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        service = ForwardingService(supervisor)
    }

    func machine(system: String = "debian-13") async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(name: "dev", image: system, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    func run(_ machine: MachineConfiguration) async throws {
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func model(_ machine: MachineConfiguration) async throws -> SnapshotsModel {
        let model = SnapshotsModel(
            machine: machine.id, service: service, jobs: jobs, files: files, quickLookFolder: Self.quickLookFolder,
            timing: SnapshotsModel.Timing(eventWait: .milliseconds(100), jobWait: .seconds(5), retry: .milliseconds(20))
        )
        #expect(await model.load())
        return model
    }

    // A row's files line: what the snapshot's folder takes, beside what deleting it frees (ADR-0124).
    @Test func aRowSaysWhatItsFilesTake() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let files = SpaceUsage(logical: 8 << 30, allocated: 2 << 30)
        await store.setSpace(
            MachineSpace(
                bundle: SpaceUsage(logical: 9 << 30, allocated: 4 << 30),
                snapshots: [SnapshotSpace(id: snapshot.id, usage: files)]),
            of: machine.id)
        await store.setReclaimable(1 << 30, of: snapshot.id)

        let model = try await model(machine)

        #expect(model.snapshots.first?.space == files)
        #expect(model.snapshots.first?.reclaimableBytes == 1 << 30)
    }

    @Test func listsNewestFirstWithOrigins() async throws {
        let machine = try await machine()
        _ = try await supervisor.createSnapshot(of: "dev", named: "first", includingMemory: false)
        try await Task.sleep(for: .seconds(1))
        _ = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.daily), includingMemory: false)

        let model = try await model(machine)

        #expect(model.snapshots.map(\.record.name) == ["Daily snapshot", "first"])
        #expect(model.snapshots.map(\.record.origin.kind) == [.schedule, .manual])
    }

    @Test func loadsEachScreenOnce() async throws {
        let machine = try await machine()
        try await store.saveThumbnail(FakeMachineControl.png, for: machine.id)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "cold", includingMemory: false)
        let model = try await model(machine)

        #expect(await model.screen(of: snapshot.id) == FakeMachineControl.png)
        #expect(await model.screen(of: snapshot.id) == FakeMachineControl.png)
        #expect(service.calls("snapshotScreen") == 1)
    }

    @Test func takeShowsAPlaceholderUntilTheJobEnds() async throws {
        var machine = try await machine()
        machine.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(machine)
        try await run(machine)
        let model = try await model(machine)
        // The screen right before the snapshot waits.
        control.holdScreenshots()

        let taking = Task { await model.takeSnapshot(named: "new", includingMemory: false) }
        try await eventually(timeout: .seconds(3)) { model.pending?.job != nil }
        #expect(model.pending?.name == "new" && model.snapshots.isEmpty)
        control.releaseScreenshots()
        await taking.value

        #expect(model.pending == nil)
        #expect(model.snapshots.map(\.record.name) == ["new"])
    }

    func memory(of model: SnapshotsModel) -> MachineActions.SnapshotMemory {
        MachineActions(model.condition).snapshotMemory
    }

    @Test func memoryIsOnForRunningMachinesOnBothEngines() async throws {
        let machine = try await machine()
        var model = try await model(machine)
        #expect(!memory(of: model).canInclude && !memory(of: model).includesByDefault)

        try await run(machine)
        model = try await self.model(machine)
        // The engine saves memory too (ADR-0064): only a stopped machine has none.
        #expect(memory(of: model).canInclude && memory(of: model).includesByDefault)
        #expect(model.memorySize == 2 << 30)
    }

    // ADR-0064: a suspended machine's snapshot clones the memory of its suspension.
    @Test func memoryIsOnForASuspendedMachine() async throws {
        let machine = try await machine()
        await store.suspend(
            machine.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct))

        let model = try await model(machine)

        #expect(model.state == .suspended)
        #expect(memory(of: model).canInclude && memory(of: model).includesByDefault)
    }

    @Test func revertAlertSaysWhatIsLostAndWhatIsSaved() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let model = try await model(machine)

        let plan = try #require(model.revertPlan(for: snapshot))

        #expect(plan.machine == "dev" && plan.target == snapshot)
        #expect(plan.afterwards == .staysStopped && plan.savedFirst == .disk(runningWorkIsLost: false))
        #expect(plan.hardware == nil)
    }

    @Test func revertAlertNamesHardwareThatChanges() async throws {
        let machine = try await machine()
        try await run(machine)
        let warm = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)
        launcher.exit(9)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        _ = try await supervisor.change(.cpuCount(4), of: "dev")
        let model = try await model(machine)

        let plan = try #require(model.revertPlan(for: warm))

        #expect(plan.afterwards == .resumes)
        #expect(plan.hardware?.from.cpuCount == 4 && plan.hardware?.to.cpuCount == 2)
    }

    // ADR-0096: its saved guest saw the processor's name it was saved with.
    @Test func aMemorySnapshotWithAnotherProcessorNameChangesHardware() async throws {
        var machine = try await machine()
        machine.operatingSystem = .windows
        machine.processor = .standard
        machine.memorySize = 4 << 30
        try await store.update(machine)
        try await run(machine)
        let warm = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)
        launcher.exit(9)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        _ = try await supervisor.change(.processorName("Lab CPU"), of: "dev")
        let model = try await model(machine)

        let plan = try #require(model.revertPlan(for: warm))

        #expect(plan.hardware?.from.processor?.name == "Lab CPU")
        #expect(plan.hardware?.to.processor == .standard)
        #expect(plan.hardware?.from.cpuCount == plan.hardware?.to.cpuCount)
    }

    @Test func revertAlertSaysUnsavedWorkIsLostWithADiskSnapshot() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await run(machine)
        let model = try await model(machine)

        let plan = try #require(model.revertPlan(for: snapshot))

        #expect(plan.afterwards == .restarts && plan.savedFirst == .disk(runningWorkIsLost: true))
    }

    // osmatesd stops it first and it stays stopped.
    @Test func revertAlertOnAMachineThatShutsDown() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await run(machine)
        try await supervisor.report(.stopping, detail: nil, for: machine.id)
        let model = try await model(machine)

        let plan = try #require(model.revertPlan(for: snapshot))

        #expect(plan.afterwards == .staysStopped && plan.savedFirst == .disk(runningWorkIsLost: true))
    }

    @Test func revertAlertOnAPausedMachineSaysNothingIsSaved() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await run(machine)
        let full = PauseReason.volumeFull(path: "/Volumes/Data/disk.img")
        try await supervisor.report(.paused, detail: full.description, pauseReason: full, for: machine.id)
        let model = try await model(machine)

        let plan = try #require(model.revertPlan(for: snapshot))

        #expect(plan.savedFirst == .nothing(full) && !plan.revertIsDefault)
    }

    // The inspector's line follows the machine: a disk snapshot restarts a running one and leaves a stopped one off.
    @Test func whatARevertDoesFollowsTheMachine() async throws {
        let machine = try await machine()
        let disk = try await supervisor.createSnapshot(of: "dev", named: "cold", includingMemory: false)
        let stopped = try await model(machine)
        #expect(stopped.afterwards(reverting: disk) == .staysStopped)
        var memory = disk
        memory.includesMemory = true
        #expect(stopped.afterwards(reverting: memory) == .resumes)

        try await run(machine)
        let running = try await model(machine)
        #expect(running.afterwards(reverting: disk) == .restarts)
        #expect(running.afterwards(reverting: memory) == .resumes)
    }

    @Test func revertDefaultButtonOnlyWithASnapshotBefore() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        #expect(try await model(machine).revertPlan(for: snapshot)?.revertIsDefault == true)
        var policy = SnapshotPolicy.standard
        policy.beforeReverting = false
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")

        let plan = try #require(try await model(machine).revertPlan(for: snapshot))

        #expect(plan.savedFirst == .notAsked && !plan.revertIsDefault)
    }

    @Test func deleteAlertSaysWhatItFrees() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        await store.setReclaimable(1_200_000_000, of: snapshot.id)
        let model = try await model(machine)

        #expect(model.details(of: snapshot.id)?.reclaimableBytes == 1_200_000_000)
        await model.delete(snapshot)
        #expect(model.snapshots.isEmpty)
    }

    @Test func followsSnapshotsChangedEvents() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let running = Task { await model.run() }
        defer { running.cancel() }

        _ = try await supervisor.createSnapshot(of: "dev", named: "from the CLI", includingMemory: false)

        try await eventually(timeout: .seconds(3)) { model.snapshots.map(\.record.name) == ["from the CLI"] }
    }

    @Test func renamesAndRefusesANameInUse() async throws {
        let machine = try await machine()
        let first = try await supervisor.createSnapshot(of: "dev", named: "a", includingMemory: false)
        _ = try await supervisor.createSnapshot(of: "dev", named: "b", includingMemory: false)
        let model = try await model(machine)

        #expect(await model.rename(first, to: "c"))
        #expect(!(await model.rename(try #require(model.details(of: first.id)?.record), to: "b")))
        #expect(model.failure?.action == .rename)
        #expect(model.isNameInUse("b") && !model.isNameInUse("a"))
        #expect(!model.isNameInUse("c", besides: first.id), "its own name is no other's")
    }

    // MARK: - The engine's Take Snapshot

    // Same rule as the library and the window.
    @Test func takeSnapshotFollowsTheEngine() async throws {
        var machine = try await machine()
        #expect(try await model(machine).canTakeSnapshot)

        try await run(machine)
        let full = PauseReason.volumeFull(path: "/Volumes/Data/disk.img")
        try await supervisor.report(.paused, detail: full.description, pauseReason: full, for: machine.id)
        let held = try await model(machine)
        #expect(!held.canTakeSnapshot)
        #expect(MachineActions(held.condition).item(.takeSnapshot).refusal == .heldByHost(full))

        launcher.exit(9)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        machine.isEphemeral = true
        try await store.update(machine)
        let temporary = try await model(machine)
        #expect(temporary.condition.origin == .temporary && !temporary.canTakeSnapshot)
    }

    // A template's snapshots are listed and deleted, never taken or reverted to (ADR-0161 point 3).
    @Test func aTemplatesSnapshotsAreShownButNotTakenOrRevertedTo() async throws {
        let machine = try await machine()
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        _ = try await supervisor.makeTemplate(of: "dev")

        let model = try await model(machine)

        #expect(model.condition.origin == .template && MachineActions(model.condition).allows(.showSnapshots))
        #expect(model.snapshots.map(\.record.name) == ["clean"])
        #expect(!model.canTakeSnapshot && !model.canRevert)
    }

    @Test func noSecondSnapshotWhileOneIsTaken() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        await store.holdStaging()

        let taking = Task { await model.takeSnapshot(named: "first", includingMemory: false) }
        try await eventually(timeout: .seconds(3)) { await store.heldStagingCount == 1 }
        #expect(model.pending != nil && !model.canTakeSnapshot && !model.canRevert)
        await store.releaseStaging()
        await taking.value

        #expect(model.canTakeSnapshot && model.canRevert)
    }

    // MARK: - Selection, order and the table's generation

    @Test func aDeletedSnapshotIsNoLongerChosen() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let model = try await model(machine)
        model.selection = snapshot.id
        #expect(model.selected?.id == snapshot.id)

        await model.delete(snapshot)

        #expect(model.selection == nil && model.selected == nil)
    }

    @Test func sortsByEachColumnAndTiesKeepTheNewestFirst() async throws {
        let machine = try await machine()
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let records = [
            SnapshotRecord(
                name: "b", createdAt: at, includesMemory: false, hardware: machine.hardware, isKept: true),
            SnapshotRecord(
                name: "a", createdAt: at.addingTimeInterval(60), includesMemory: false, isCrashConsistent: true,
                origin: .schedule(.daily), hardware: machine.hardware),
            SnapshotRecord(
                name: "C", createdAt: at.addingTimeInterval(120), includesMemory: true, origin: .guest(account: "alex"),
                hardware: machine.hardware, networkPath: .direct),
        ]
        for record in records {
            try await store.commitSnapshot(record, screen: nil, of: machine.id)
        }
        // b takes the most and C the least.
        let spaces = records.enumerated().map { index, record in
            SnapshotSpace(id: record.id, usage: SpaceUsage(logical: 4, allocated: UInt64(3 - index)))
        }
        await store.setSpace(
            MachineSpace(bundle: SpaceUsage(logical: 9, allocated: 9), snapshots: spaces), of: machine.id)
        let model = try await model(machine)
        func names(_ key: SnapshotSort.Key, ascending: Bool) -> [String] {
            model.sort = SnapshotSort(key, ascending: ascending)
            return model.rows.map(\.record.name)
        }

        #expect(model.sort == .newestFirst && model.rows.map(\.record.name) == ["C", "a", "b"])
        #expect(names(.created, ascending: true) == ["b", "a", "C"])
        #expect(names(.name, ascending: true) == ["a", "b", "C"])
        #expect(names(.name, ascending: false) == ["C", "b", "a"])
        #expect(names(.contents, ascending: true) == ["C", "b", "a"])
        #expect(names(.origin, ascending: true) == ["b", "a", "C"])
        #expect(names(.size, ascending: false) == ["b", "a", "C"])
        #expect(names(.kept, ascending: false) == ["b", "C", "a"])
    }

    // The table reloads when the rows, their order or the snapshot being taken change, and not otherwise.
    @Test func theGenerationMovesWithWhatTheTableShows() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let model = try await model(machine)
        var generation = model.generation

        model.selection = snapshot.id
        #expect(model.generation == generation, "a choice is the table's own")
        model.sort = SnapshotSort(.name, ascending: true)
        #expect(model.generation > generation)
        generation = model.generation
        model.sort = SnapshotSort(.name, ascending: true)
        #expect(model.generation == generation)

        await model.setKept(snapshot, true)
        #expect(model.generation > generation && model.rows.first?.record.isKept == true)
    }

    // A refused change reloads the row, whose checkbox shows the snapshot as it is.
    @Test func aRefusedKeepPutsTheCheckboxBack() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let model = try await model(machine)
        let generation = model.generation
        try await supervisor.deleteSnapshot(snapshot.id.uuidString, of: "dev")

        await model.setKept(snapshot, true)

        #expect(model.failure?.action == .keep)
        #expect(model.generation > generation)
    }

    // MARK: - Quick Look

    @Test func quickLookCopiesTheScreenUnderItsNameAndRemovesItWhenClosed() async throws {
        let machine = try await machine()
        try await store.saveThumbnail(FakeMachineControl.png, for: machine.id)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "before: a/b", includingMemory: false)
        let model = try await model(machine)

        let copy = try #require(await model.quickLookCopy(of: snapshot.id))

        let folder = Self.quickLookFolder.appending(path: copy.deletingLastPathComponent().lastPathComponent)
        #expect(copy == folder.appending(path: "before- a-b.png"))
        #expect(files[file: copy.path(percentEncoded: false)] == FakeMachineControl.png)
        model.closeQuickLook()
        #expect(files[file: copy.path(percentEncoded: false)] == nil)
        #expect(files.removed == [folder.path(percentEncoded: false)])
    }

    // Leaving the view while the screen loads: no copy is made, and the view shows none.
    @Test func aCloseWhileTheScreenLoadsLeavesNoCopy() async throws {
        let machine = try await machine()
        try await store.saveThumbnail(FakeMachineControl.png, for: machine.id)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: false)
        let model = try await model(machine)
        await store.holdScreens()

        let copying = Task { await model.quickLookCopy(of: snapshot.id) }
        try await eventually(timeout: .seconds(3)) { await store.heldScreenCount == 1 }
        model.closeQuickLook()
        await store.releaseScreens()

        #expect(await copying.value == nil)
        #expect(try files.contents(of: Self.quickLookFolder.path(percentEncoded: false)).isEmpty)
        #expect(model.failure == nil)
    }

    // Leaving the view while the copy is written: the copy goes once written, without an alert.
    @Test func aCloseWhileTheCopyIsWrittenRemovesIt() async throws {
        let machine = try await machine()
        try await store.saveThumbnail(FakeMachineControl.png, for: machine.id)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: false)
        let model = try await model(machine)
        files.holdWrites()

        let copying = Task { await model.quickLookCopy(of: snapshot.id) }
        try await eventually(timeout: .seconds(3)) { files.heldWrites == 1 }
        model.closeQuickLook()
        files.releaseWrites()

        #expect(await copying.value == nil)
        #expect(try files.contents(of: Self.quickLookFolder.path(percentEncoded: false)).isEmpty)
        #expect(files.removed.count == 1)
        #expect(model.failure == nil)
    }

    // A second request overtakes the first, whose copy goes, and keeps its own until Quick Look closes.
    @Test func aLaterRequestKeepsItsCopyWhenAnEarlierOneEnds() async throws {
        let machine = try await machine()
        try await store.saveThumbnail(FakeMachineControl.png, for: machine.id)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: false)
        let model = try await model(machine)
        files.holdWrites()
        let first = Task { await model.quickLookCopy(of: snapshot.id) }
        try await eventually(timeout: .seconds(3)) { files.heldWrites == 1 }

        let second = Task { await model.quickLookCopy(of: snapshot.id) }
        try await eventually(timeout: .seconds(3)) { files.heldWrites == 2 }
        files.releaseWrites()

        #expect(await first.value == nil)
        let copy = try #require(await second.value)
        #expect(files[file: copy.path(percentEncoded: false)] == FakeMachineControl.png)
        #expect(
            try files.contents(of: Self.quickLookFolder.path(percentEncoded: false)) == [
                copy.deletingLastPathComponent().lastPathComponent
            ])
    }

    @Test func aSnapshotWithoutAScreenHasNoQuickLook() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "dark", includingMemory: false)
        let model = try await model(machine)

        #expect(await model.quickLookCopy(of: snapshot.id) == nil)
        #expect(model.failure == nil)
    }

    // MARK: - Deleted machines and osmatesd's restarts

    @Test func aDeletedMachineEndsTheRunWithoutAnAlert() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let asked = service.calls("events")
        let running = Task { await model.run() }
        try await eventually(timeout: .seconds(3)) { service.calls("events") >= asked + 2 }

        try await supervisor.deleteMachine(named: "dev")

        await running.value
        #expect(model.isGone && model.failure == nil)
    }

    // As for a window restored after its machine was deleted.
    @Test func aMachineDeletedBeforeTheFirstLoadEndsTheRun() async throws {
        let machine = try await machine()
        try await supervisor.deleteMachine(named: "dev")
        let model = SnapshotsModel(
            machine: machine.id, service: service, jobs: jobs, files: files, quickLookFolder: Self.quickLookFolder,
            timing: SnapshotsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)))

        await model.run()

        #expect(model.isGone && !model.isLoaded && model.failure == nil)
    }

    @Test func waitsQuietlyWhileTheConnectionIsInterrupted() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let asked = service.calls("events")
        let running = Task { await model.run() }
        defer { running.cancel() }
        try await eventually(timeout: .seconds(3)) { service.calls("events") >= asked + 2 }

        service.interrupt(with: TestFailure())
        try await eventually(timeout: .seconds(3)) { model.connectionProblem != nil }
        let tries = service.calls("status")
        try await eventually(timeout: .seconds(3)) { service.calls("status") >= tries + 3 }
        #expect(model.failure == nil && model.isLoaded && !model.isGone)
        _ = try await supervisor.createSnapshot(of: "dev", named: "meanwhile", includingMemory: false)
        service.restart(as: supervisor)

        try await eventually(timeout: .seconds(3)) {
            model.connectionProblem == nil && model.snapshots.map(\.record.name) == ["meanwhile"]
        }
        #expect(model.failure == nil)
    }

    // The restarted osmatesd numbers its events from 1 again, which the model would otherwise wait past.
    @Test func followsAnOsmatesdThatRestarted() async throws {
        let machine = try await machine()
        for count in 3...8 {
            _ = try await supervisor.change(.cpuCount(count), of: "dev")
        }
        let model = try await model(machine)
        let asked = service.calls("events")
        let running = Task { await model.run() }
        defer { running.cancel() }
        // Following: run's load asked once, and the first wait for events is under way.
        try await eventually(timeout: .seconds(3)) { service.calls("events") >= asked + 2 }
        let restarted = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 2, version: "1", startedAt: Date(timeIntervalSince1970: 2000))

        service.restart(as: restarted)
        _ = try await restarted.createSnapshot(of: "dev", named: "after the restart", includingMemory: false)

        try await eventually(timeout: .seconds(3)) { model.snapshots.map(\.record.name) == ["after the restart"] }
        #expect(model.failure == nil)
    }
}
