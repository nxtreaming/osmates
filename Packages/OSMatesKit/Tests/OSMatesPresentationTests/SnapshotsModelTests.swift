import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Snapshots window's model over the real supervisor and job queue with fakes (ADR-0079).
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
            machine: machine.id, service: service, jobs: jobs,
            timing: SnapshotsModel.Timing(eventWait: .milliseconds(100), jobWait: .seconds(5), retry: .milliseconds(20))
        )
        #expect(await model.load())
        return model
    }

    func until(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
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
        try await until { model.pending?.job != nil }
        #expect(model.pending?.name == "new" && model.snapshots.isEmpty)
        control.releaseScreenshots()
        await taking.value

        #expect(model.pending == nil)
        #expect(model.snapshots.map(\.record.name) == ["new"])
    }

    @Test func memoryIsOnForRunningMachinesOnBothEngines() async throws {
        let machine = try await machine()
        var model = try await model(machine)
        #expect(!model.takeOptions.canIncludeMemory && !model.takeOptions.includesMemoryByDefault)

        try await run(machine)
        model = try await self.model(machine)
        // The engine saves memory too since WE-03 (ADR-0064): only a stopped machine has none.
        #expect(model.takeOptions.canIncludeMemory && model.takeOptions.includesMemoryByDefault)
        #expect(model.takeOptions.memorySize == 2 << 30)
    }

    // ADR-0064: a suspended machine's snapshot clones the memory of its suspension.
    @Test func memoryIsOnForASuspendedMachine() async throws {
        let machine = try await machine()
        await store.suspend(
            machine.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct))

        let model = try await model(machine)

        #expect(model.state == .suspended)
        #expect(model.takeOptions.canIncludeMemory && model.takeOptions.includesMemoryByDefault)
    }

    @Test func revertAlertSaysWhatIsLostAndWhatIsSaved() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let model = try await model(machine)

        let plan = try #require(model.revertPlan(for: snapshot))

        #expect(plan.machine == "dev" && plan.target == snapshot)
        #expect(plan.afterwards == .staysStopped && plan.savedFirst == .disk(runningWorkIsLost: false))
        #expect(plan.hardware == nil && plan.undoes == nil)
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

    @Test func revertDefaultButtonOnlyWithASnapshotBefore() async throws {
        let machine = try await machine()
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        #expect(try await model(machine).revertPlan(for: snapshot)?.revertIsDefault == true)
        var policy = SnapshotPolicy.standard
        policy.beforeReverting = false
        _ = try await supervisor.change(.snapshotPolicy(policy), of: "dev")

        let plan = try #require(try await model(machine).revertPlan(for: snapshot))

        #expect(plan.savedFirst == .notAsked && !plan.revertIsDefault)
    }

    func sessionMark(_ client: String) -> AgentSessionMark {
        AgentSessionMark(
            clientKey: client, clientName: client,
            session: .process(MachineOwner(processIdentifier: 4242, startedAt: .now)),
            startedAt: .now)
    }

    // Undo Agent Session goes to the newest session snapshot, which stays the way back after an undo
    // (ADR-0077 point 10), and saves the machine first.
    @Test func undoTargetsTheNewestSession() async throws {
        let machine = try await machine()
        _ = try await supervisor.takeSnapshot(
            of: machine, origin: .agentSession(sessionMark("codex")), includingMemory: false)
        try await Task.sleep(for: .seconds(1))
        let newest = try await supervisor.takeSnapshot(
            of: machine, origin: .agentSession(sessionMark("claude-code")), includingMemory: false)
        let model = try await model(machine)

        let target = try #require(model.undoTarget)
        #expect(target.id == newest.id && target.session?.clientName == "claude-code")
        #expect(model.revertPlan(for: target, undoing: true)?.undoes?.clientName == "claude-code")
        #expect(model.revertPlan(for: target)?.undoes == nil)

        var asked: [UUID] = []
        await model.undoAgentSession { plan in
            asked.append(plan.target.id)
            return true
        }

        #expect(asked == [newest.id])
        #expect(model.failure == nil)
        #expect(model.undoTarget?.id == newest.id)
        #expect(model.snapshots.first?.record.name == "Before undoing claude-code session")
    }

    // claude-code's session snapshot is taken while the question about codex's is open (ADR-0077 point 10).
    @Test(arguments: [true, false]) func aSessionSnapshotReplacedAfterTheQuestionIsAskedAboutAgain(confirms: Bool)
        async throws
    {
        let machine = try await machine()
        let confirmed = try await supervisor.takeSnapshot(
            of: machine, origin: .agentSession(sessionMark("codex")), includingMemory: false)
        let model = try await model(machine)
        var asked: [SnapshotRecord] = []

        await model.undoAgentSession { plan in
            asked.append(plan.target)
            guard asked.count == 1 else { return confirms }
            _ = try? await supervisor.takeSnapshot(
                of: machine, origin: .agentSession(sessionMark("claude-code")), includingMemory: false)
            return true
        }

        #expect(asked.map { $0.session?.clientName } == ["codex", "claude-code"])
        #expect(asked.first?.id == confirmed.id && model.failure == nil)
        let reverts = await store.reverts.map(\.snapshot)
        #expect(reverts == (confirms ? asked.suffix(1).map(\.id) : []))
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

        try await until { model.snapshots.map(\.record.name) == ["from the CLI"] }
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
    }

    // MARK: - Deleted machines and osmatesd's restarts

    @Test func aDeletedMachineEndsTheRunWithoutAnAlert() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let asked = service.calls("events")
        let running = Task { await model.run() }
        try await until { service.calls("events") >= asked + 2 }

        try await supervisor.deleteMachine(named: "dev")

        await running.value
        #expect(model.isGone && model.failure == nil)
    }

    // As for a window restored after its machine was deleted.
    @Test func aMachineDeletedBeforeTheFirstLoadEndsTheRun() async throws {
        let machine = try await machine()
        try await supervisor.deleteMachine(named: "dev")
        let model = SnapshotsModel(
            machine: machine.id, service: service, jobs: jobs,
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
        try await until { service.calls("events") >= asked + 2 }

        service.interrupt(with: TestFailure())
        try await until { model.connectionProblem != nil }
        let tries = service.calls("status")
        try await until { service.calls("status") >= tries + 3 }
        #expect(model.failure == nil && model.isLoaded && !model.isGone)
        _ = try await supervisor.createSnapshot(of: "dev", named: "meanwhile", includingMemory: false)
        service.restart(as: supervisor)

        try await until { model.connectionProblem == nil && model.snapshots.map(\.record.name) == ["meanwhile"] }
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
        try await until { service.calls("events") >= asked + 2 }
        let restarted = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 2, version: "1", startedAt: Date(timeIntervalSince1970: 2000))

        service.restart(as: restarted)
        _ = try await restarted.createSnapshot(of: "dev", named: "after the restart", includingMemory: false)

        try await until { model.snapshots.map(\.record.name) == ["after the restart"] }
        #expect(model.failure == nil)
    }
}
