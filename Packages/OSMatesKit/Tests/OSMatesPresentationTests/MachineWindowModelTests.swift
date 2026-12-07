import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A machine window's model: the runner's reports and the worker's own requests, and osmatesd's on the worker's
// connection (ADR-0048).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineWindowModelTests {
    let launcher = FakeWorkerLauncher()
    let control = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let supervisor: VirtualMachineSupervisor
    let engine = FakeEngine()

    // This worker keeps its window after a stop, and a delete waits for it up to `workerExit` from the stop.
    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(),
            processIdentifier: 1, version: "1", timing: VirtualMachineSupervisor.Timing(workerExit: .milliseconds(500)))
    }

    // A library machine that osmatesd runs in worker 7, and this worker's runner of it.
    func running(service: (any VirtualMachineService)? = nil, jobs: (any JobService)? = nil) async throws
        -> (model: MachineWindowModel, machine: FakeMachine, run: Task<Void, Never>)
    {
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.display = DisplaySpec(width: 1280, height: 800)
        let configuration = try await supervisor.createMachine(request)
        _ = try await supervisor.startMachine(named: "dev")
        return try await window(
            of: VirtualMachineSpec(
                id: configuration.id, name: "dev", cpuCount: 2, memorySize: 2 << 30,
                boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/nvram.bin"))),
                display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux),
            service: service, jobs: jobs)
    }

    // A machine osmatesd started in worker 7, and the window this worker shows of it.
    func window(
        of spec: VirtualMachineSpec, startWait: Duration = .seconds(5),
        hostNetwork: FakeHostNetwork = FakeHostNetwork(),
        service: (any VirtualMachineService)? = nil, jobs: (any JobService)? = nil, discImages: FakeDiscImages? = nil
    ) async throws -> (model: MachineWindowModel, machine: FakeMachine, run: Task<Void, Never>) {
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: hostNetwork, guestAgents: .success(FakeGuestAgent.packages),
            discImages: discImages)
        let model = MachineWindowModel(
            spec: spec, runner: runner, service: service ?? supervisor, jobs: jobs, worker: 7,
            timing: MachineWindowModel.Timing(
                eventWait: .milliseconds(100), startWait: startWait, shutdownWait: .seconds(5),
                retry: .milliseconds(20)))
        Task { await model.follow() }
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually(timeout: .seconds(3)) { model.report.state == .running }
        return (model, try #require(engine.machines.first), run)
    }

    // The machine stopped, and osmatesd has it so.
    func stop(_ model: MachineWindowModel, _ machine: FakeMachine, _ run: Task<Void, Never>) async throws {
        machine.finish(with: .stopped)
        await run.value
        try await supervisor.report(.stopped, detail: nil, for: model.spec.id)
    }

    // ADR-0054: the window's keyboard shortcuts change through osmatesd, as the clipboard's do.
    @Test func setsTheShortcutsThroughOsmatesd() async throws {
        let (model, machine, run) = try await running()
        #expect(model.shortcuts == .mac, "unset is Mac Style")

        try await model.setShortcuts(.pc)

        #expect(control.appliedChanges == [.shortcuts(.pc)])
        try await stop(model, machine, run)
    }

    @Test func shortcutsFollowTheSpecUntilTheRunnerReports() {
        func model(_ system: GuestOperatingSystem, _ shortcuts: ShortcutProfile?) -> MachineWindowModel {
            let spec = VirtualMachineSpec(
                name: "vm", cpuCount: 2, memorySize: 2 << 30,
                boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/vm/nvram.bin"))), guestSystem: system,
                shortcuts: shortcuts)
            let runner = VirtualMachineRunner(
                id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
                engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages))
            return MachineWindowModel(spec: spec, runner: runner, service: supervisor, worker: 7)
        }

        #expect(model(.windows, .pc).shortcuts == .pc)
        #expect(model(.linux, nil).shortcuts == .mac)
        #expect(model(.macOS, nil).shortcuts == nil)
    }

    // A spec file may leave the system out; a macOS boot still runs macOS, which gets the Mac's keys as they are.
    @Test func aMacOSBootWithoutASystemHasNoShortcuts() {
        let spec = VirtualMachineSpec(
            name: "vm", cpuCount: 2, memorySize: 2 << 30,
            boot: .macOS(
                MacOSBoot(hardwareModel: URL(filePath: "/vm/model"), auxiliaryStorage: URL(filePath: "/vm/aux"))),
            display: DisplaySpec(width: 1920, height: 1200))
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages))
        let model = MachineWindowModel(spec: spec, runner: runner, service: supervisor, worker: 7)

        #expect(model.shortcuts == nil)
        #expect(model.traits.system == .macOS && !model.traits.hasShortcutStyles)
    }

    @Test func followsTheRunnersReports() async throws {
        let (model, machine, run) = try await running()
        #expect(model.commands.primary == .pause)

        try await model.pause()

        try await eventually(timeout: .seconds(3)) { model.report.state == .paused }
        #expect(model.report.pauseReason == .person && model.commands.primary == .resume)
        #expect(model.condition.isPausedByThePerson)
        try await model.resume()
        try await eventually(timeout: .seconds(3)) { model.report.state == .running }
        #expect(machine.pauses == ["pause", "resume"])
        machine.finish(with: .stopped)
        await run.value
        try await eventually(timeout: .seconds(3)) { model.report.state == .stopped }
    }

    @Test func learnsWhetherItIsALibraryMachine() async throws {
        let (model, machine, run) = try await running()
        #expect(model.traits.origin == nil && !model.commands.canTakeSnapshot && !model.hasLibraryWindows)

        try await model.learnTraits()

        #expect(model.traits.origin == .library(isEphemeral: false) && !model.traits.isAgentSandbox)
        #expect(model.commands.canTakeSnapshot && model.hasLibraryWindows)
        machine.finish(with: .stopped)
        await run.value
    }

    // Its menus keep the clipboard off and the network limited (ADR-0082 point 12).
    @Test func learnsThatItIsAnAgentSandbox() async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let sandbox = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "sbx", preset: .agentSandbox))
        _ = try await supervisor.startMachine(named: "sbx")
        let (model, machine, run) = try await window(
            of: VirtualMachineSpec(
                id: sandbox.id, name: "sbx", cpuCount: 2, memorySize: 2 << 30,
                boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/sbx/nvram.bin"))), guestSystem: .linux))

        try await model.learnTraits()

        #expect(model.traits.origin == .library(isEphemeral: true) && model.traits.isAgentSandbox)
        machine.finish(with: .stopped)
        await run.value
    }

    // Undo Agent Session's question names the session's snapshot and what the revert saves first (ADR-0079).
    @Test func sessionUndoNamesTheSnapshotAndWhatIsSavedFirst() async throws {
        let (model, machine, run) = try await running()
        #expect(try await model.sessionUndo()?.snapshot == nil)
        let configuration = try await supervisor.library.machine(named: "dev")
        let mark = AgentSessionMark(
            clientKey: "k", clientName: "claude-code",
            session: .process(MachineOwner(processIdentifier: 4242, startedAt: .now)), startedAt: .now)
        let session = try await supervisor.takeSnapshot(
            of: configuration, origin: .agentSession(mark), includingMemory: false)

        let undo = try #require(try await model.sessionUndo())

        #expect(undo.snapshot.id == session.id && undo.savedFirst == .disk(runningWorkIsLost: true))
        machine.finish(with: .stopped)
        await run.value
    }

    // claude-code's session snapshot is taken while the question about codex's is open (ADR-0077 point 10).
    @Test(arguments: [true, false]) func undoAsksAgainWhenAnotherSessionSnapshotBecameTheLatest(confirms: Bool)
        async throws
    {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)
        let configuration = try await supervisor.library.machine(named: "dev")
        func taken(by client: String) async throws -> SnapshotRecord {
            let mark = AgentSessionMark(
                clientKey: client, clientName: client,
                session: .process(MachineOwner(processIdentifier: 4242, startedAt: .now)), startedAt: .now)
            return try await supervisor.takeSnapshot(
                of: configuration, origin: .agentSession(mark), includingMemory: false)
        }
        let confirmed = try await taken(by: "codex")
        let way = try #require(try await model.sessionUndo())
        #expect(way.snapshot.id == confirmed.id)
        var asked: [String?] = []

        try await model.undoAgentSession(from: way) { way in
            asked.append(way.snapshot.session?.clientName)
            guard asked.count == 1 else { return confirms }
            _ = try? await taken(by: "claude-code")
            return true
        }

        #expect(asked == ["codex", "claude-code"])
        let names = try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record.name)
        #expect(names.contains("Before undoing claude-code session") == confirms, "\(names)")
        #expect(!names.contains("Before undoing codex session"))
    }

    // ADR-0063: the machine joins the library only once the install worker has exited.
    @Test func anInstallationKnowsItsOriginWithoutAsking() async throws {
        let spec = VirtualMachineSpec(
            name: "win", cpuCount: 4, memorySize: 8 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/win/nvram.bin"))), guestSystem: .windows)
        let service = ForwardingService(supervisor)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages))
        let model = MachineWindowModel(spec: spec, runner: runner, service: service, worker: 7, origin: .installation)

        #expect(try await model.learnTraits() == .installation)
        #expect(service.calls("info") == 0)
        await #expect(throws: ServiceError.creationExists("win", interrupted: false)) {
            try await model.start(forThePerson: true)
        }
        #expect(service.calls("start") == 0 && service.calls("startMachine") == 0)
    }

    // Until osmatesd says where the machine comes from, a stopped window offers no Start.
    @Test func asksAgainForTraitsOsmatesdDidNotGive() async throws {
        let (_, machine, run) = try await running()
        let service = ForwardingService(
            VirtualMachineSupervisor(
                networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(),
                hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1"))
        let runner = VirtualMachineRunner(
            id: machine.spec.id, worker: 7,
            coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: machine.spec)), engine: engine,
            hostNetwork: FakeHostNetwork(),
            guestAgents: .success(FakeGuestAgent.packages))
        let model = MachineWindowModel(spec: machine.spec, runner: runner, service: service, worker: 7)

        await #expect(throws: ServiceError.self) { try await model.learnTraits() }
        #expect(model.traits.origin == nil)
        #expect(!MachineCommands(MachineReport(state: .stopped), traits: model.traits).canDoPrimary)
        service.restart(as: supervisor)
        try await model.learnTraits()

        #expect(model.traits.origin == .library(isEphemeral: false))
        #expect(service.calls("info") == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func sendsKeysAsAPress() async throws {
        let (model, machine, run) = try await running()

        try await model.send(.controlAltDelete)

        #expect(machine.performed == [.press(Keystroke(.forwardDelete, modifiers: [.control, .option]))])
        machine.finish(with: .stopped)
        await run.value
    }

    // Start waits for the machine to run in its new worker, which takes the person over.
    @Test func startsAStoppedMachineAndReturnsItsNewWorker() async throws {
        let (model, machine, run) = try await running()
        try await model.learnTraits()
        try await stop(model, machine, run)

        let start = Task { try await model.start(forThePerson: true) }
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 2 }
        #expect(model.isStarting)
        _ = try await supervisor.checkIn(model.spec.id, worker: 42, control: control)
        try await supervisor.report(.running, detail: nil, for: model.spec.id)

        #expect(try await start.value == 42)
        #expect(!model.isStarting)
        #expect(control.windowShows == 1, "the person pressed Start here: the new window has them (ADR-0074)")
    }

    // ADR-0074: the new worker's window waits for a click when the person never came to the stopped one.
    @Test func aStartFromAWindowThePersonNeverCameToShowsNoWindow() async throws {
        let (model, machine, run) = try await running()
        try await model.learnTraits()
        try await stop(model, machine, run)

        let start = Task { try await model.start(forThePerson: false) }
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 2 }
        _ = try await supervisor.checkIn(model.spec.id, worker: 42, control: control)
        try await supervisor.report(.running, detail: nil, for: model.spec.id)

        #expect(try await start.value == 42)
        #expect(control.windowShows == 0)
    }

    // A new window osmatesd does not reach waits for a click, and the start still hands over (ADR-0074).
    @Test func aStartHandsOverWhenTheWindowIsNotShown() async throws {
        let service = ForwardingService(supervisor)
        service.refusesWindowShows = true
        let (model, machine, run) = try await running(service: service)
        try await model.learnTraits()
        try await stop(model, machine, run)

        let start = Task { try await model.start(forThePerson: true) }
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 2 }
        _ = try await supervisor.checkIn(model.spec.id, worker: 42, control: control)
        try await supervisor.report(.running, detail: nil, for: model.spec.id)

        #expect(try await start.value == 42)
        #expect(service.calls("showWindow") == 1 && control.windowShows == 0)
    }

    // A machine from a spec file starts from its spec again, not from the memory it was restored from.
    @Test func startsASpecFileMachineWithoutItsSavedState() async throws {
        var spec = VirtualMachineSpec(
            name: "file", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/file/nvram.bin"))),
            disks: [DiskSpec(image: URL(filePath: "/file/disk.img"))], display: DisplaySpec(width: 1280, height: 800),
            guestSystem: .linux)
        spec.savedState = .snapshot(URL(filePath: "/file/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        _ = try await supervisor.start(spec)
        let (model, machine, run) = try await window(of: spec)
        #expect(try await model.learnTraits() == .specFile)
        #expect(!model.hasLibraryWindows)
        try await stop(model, machine, run)

        let start = Task { try await model.start(forThePerson: true) }
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 2 }
        let assignment = try await supervisor.checkIn(spec.id, worker: 42, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        #expect(assignment.spec.savedState == nil)
        #expect(try await start.value == 42)
    }

    @Test func aStartThatFailsSaysWhy() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)

        let start = Task { try await model.start(forThePerson: true) }
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 2 }
        _ = try await supervisor.checkIn(model.spec.id, worker: 42, control: control)
        try await supervisor.report(.failed, detail: "the disk is missing", for: model.spec.id)

        await #expect(throws: ServiceFailure(explanation: Explanation(problem: "the disk is missing"))) {
            try await start.value
        }
        #expect(!model.isStarting)
    }

    @Test func aStartGivesUpAfterItsWait() async throws {
        var request = MachineRequest(
            name: "slow", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.display = DisplaySpec(width: 1280, height: 800)
        let configuration = try await supervisor.createMachine(request)
        _ = try await supervisor.startMachine(named: "slow")
        let (model, machine, run) = try await window(
            of: VirtualMachineSpec(
                id: configuration.id, name: "slow", cpuCount: 2, memorySize: 2 << 30,
                boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/slow/nvram.bin"))),
                display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux),
            startWait: .milliseconds(300))
        try await stop(model, machine, run)

        await #expect(throws: ServiceError.launchFailed("The machine did not start within 0.3 seconds.")) {
            try await model.start(forThePerson: true)
        }
        #expect(launcher.launched.count == 2, "osmatesd started it; no worker ran it in time")
    }

    // Whether `waitUntilReplaced` returns within `limit`; a wait still going then is cancelled.
    func isReplaced(_ model: MachineWindowModel, within limit: Duration = .seconds(3)) async -> Bool {
        let wait = Task { try await model.waitUntilReplaced() }
        let timeout = Task {
            try await Task.sleep(for: limit)
            wait.cancel()
        }
        defer { timeout.cancel() }
        return (try? await wait.value) != nil
    }

    @Test func isReplacedByAStartElsewhere() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)

        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(model.spec.id, worker: 43, control: control)
        #expect(!(await isReplaced(model, within: .milliseconds(300))), "worker 43 has not reported yet")
        try await supervisor.report(.running, detail: nil, for: model.spec.id)

        #expect(await isReplaced(model))
    }

    // The new worker's window says why; this one would otherwise stay behind it.
    @Test func isReplacedByAStartElsewhereThatFails() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)

        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(model.spec.id, worker: 43, control: control)
        try await supervisor.report(.failed, detail: "The TPM's state in /dev/tpm is damaged.", for: model.spec.id)

        #expect(await isReplaced(model))
    }

    @Test func isReplacedWhenTheMachineIsDeleted() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)
        let wait = Task { await isReplaced(model) }
        try await Task.sleep(for: .milliseconds(200))

        try await supervisor.deleteMachine(named: "dev")

        #expect(await wait.value)
    }

    // A Start from here says in this window why it failed, and the window stays for the next start.
    @Test func staysAfterItsOwnStartFails() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)

        let start = Task { try await model.start(forThePerson: true) }
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 2 }
        _ = try await supervisor.checkIn(model.spec.id, worker: 42, control: control)
        try await supervisor.report(.failed, detail: "the disk is missing", for: model.spec.id)
        await #expect(throws: ServiceFailure(explanation: Explanation(problem: "the disk is missing"))) {
            try await start.value
        }
        #expect(!(await isReplaced(model, within: .milliseconds(300))))

        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(model.spec.id, worker: 43, control: control)
        try await supervisor.report(.running, detail: nil, for: model.spec.id)
        #expect(await isReplaced(model))
    }

    @Test func takesASnapshotThroughOsmatesd() async throws {
        let (model, machine, run) = try await running()

        let snapshot = try await model.takeSnapshot(named: "before", includingMemory: false)

        #expect(snapshot.name == "before")
        #expect(control.snapshots.count == 1)
        machine.finish(with: .stopped)
        await run.value
    }
}

// Take Control stops the agent in this worker's runner at once; Resume Agent and End Agent Session go through osmatesd
// (ADR-0085).
extension MachineWindowModelTests {
    static let lease = MachineLease(
        machine: VirtualMachineID(),
        holder: LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 100))),
            clientKey: "claude", name: "claude-code", displayName: "“claude-code” by Anthropic PBC"),
        acquiredAt: Date(timeIntervalSince1970: 2_000_000_000))

    @Test func takeControlTellsTheRunner() async throws {
        let spec = VirtualMachineSpec(
            name: "dev", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/nvram.bin"))), guestSystem: .linux)
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            guestAgents: .success(FakeGuestAgent.packages))
        _ = try await runner.beginControl(ControlState(Self.lease))
        let model = MachineWindowModel(spec: spec, runner: runner, service: supervisor, worker: 7)

        await model.takeControl()

        try await eventually(timeout: .seconds(3)) { coordinator.events.contains(.personTookControl) }
        var latest: MachineReport?
        for await report in await runner.reports() {
            latest = report
            break
        }
        #expect(latest?.control?.isPaused == true)
    }

    @Test func resumeAgentAndEndAgentSessionForward() async throws {
        let service = ForwardingService(supervisor)
        let (_, machine, run) = try await running(service: service)
        let spec = machine.spec
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages))
        let model = MachineWindowModel(spec: spec, runner: runner, service: service, worker: 7)

        await #expect(throws: ServiceError.self) { try await model.resumeAgent() }
        await #expect(throws: ServiceError.self) { try await model.endAgentSession() }

        #expect(service.calls("control") == 2)
        machine.finish(with: .stopped)
        await run.value
    }
}

// Closing a window only hides it; a run's throwaway clone osmatesd kept for the person goes then (ADR-0085).
extension MachineWindowModelTests {
    func keptClone() -> (MachineWindowModel, VirtualMachineRunner, FakeWorkerCoordinator) {
        let spec = VirtualMachineSpec(
            name: "dev-run", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/nvram.bin"))), guestSystem: .linux)
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            guestAgents: .success(FakeGuestAgent.packages))
        let model = MachineWindowModel(
            spec: spec, runner: runner, service: supervisor, worker: 7, origin: .library(isEphemeral: true))
        return (model, runner, coordinator)
    }

    static var kept: ControlState {
        var lease = lease
        lease.pausedSince = .now
        return ControlState(lease, discardsOnReturn: true)
    }

    @Test func closingTheWindowOfAKeptCloneTellsOsmatesd() async throws {
        let (model, runner, coordinator) = keptClone()
        await model.windowShown()
        await model.windowClosed()
        #expect(coordinator.events.isEmpty, "nothing is kept yet")

        try await runner.showControl(Self.kept)
        #expect(coordinator.events == [.keptCloneUnseen], "closed before the run ended")
        await model.windowShown()
        await model.windowClosed()

        #expect(coordinator.events == [.keptCloneUnseen, .keptCloneUnseen])
    }

    @Test func aKeptCloneWhoseWindowShowsWaitsForItsClose() async throws {
        let (model, runner, coordinator) = keptClone()
        await model.windowShown()

        try await runner.showControl(Self.kept)
        try await runner.showControl(nil)
        #expect(coordinator.events.isEmpty)
        await model.windowClosed()

        #expect(coordinator.events == [.keptCloneUnseen])
    }

    // A Linux machine with a place for its memory.
    func runningToQuit(on engine: FakeEngine) async throws -> (MachineWindowModel, Task<Void, Never>) {
        var spec = VirtualMachineSpec(
            name: "quit", cpuCount: 1, memorySize: 1 << 30,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/guest/Image"), commandLine: "console=hvc0")))
        spec.suspension = URL(filePath: "/machines/quit/suspended", directoryHint: .isDirectory)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages),
            suspensions: FakeSuspensionStore())
        let model = MachineWindowModel(spec: spec, runner: runner, service: supervisor, worker: 7)
        Task { await model.follow() }
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually(timeout: .seconds(3)) { model.report.state == .running }
        return (model, run)
    }

    // ADR-0091: a Quit's question reads whether the runner can suspend the machine now. A guest whose memory needs its
    // USB driver cannot until its agent tells (ADR-0079 point 13).
    @Test func quitPlanReadsTheRunner() async throws {
        let unsupported = "Apple Virtualization cannot save this machine's configuration"
        let cases: [(MemorySaving, QuitPlan)] = [
            (.unsupported(unsupported), .ask(.shutDown(.unsupported(unsupported), cutsPower: false))),
            (.whileGuestDrivesUSB, .ask(.shutDown(.memoryRefused(.notToldByAgent), cutsPower: false))),
            (.supported, .ask(.suspendOrShutDown)),
        ]
        for (saving, plan) in cases {
            let engine = FakeEngine()
            engine.memorySaving = saving
            engine.prepareGuest = { $0.isReachable = false }
            let (model, run) = try await runningToQuit(on: engine)

            #expect(await model.quitPlan(choice: .ask) == plan)

            try #require(engine.machines.first).finish(with: .stopped)
            await run.value
        }
    }

    // Shut Down on a machine whose stop keeps power reads no refusal, so it does not wait for the agent's answer.
    @Test func aQuitThatShutsDownAsksTheGuestNothing() async throws {
        let engine = FakeEngine()
        engine.memorySaving = .whileGuestDrivesUSB
        let (model, run) = try await runningToQuit(on: engine)
        let machine = try #require(engine.machines.first)
        try await eventually(timeout: .seconds(3)) { machine.guest.answered.contains("usb/controllers") }
        machine.guest.holdsUSBControllers = true
        let asked = machine.guest.answered.filter { $0 == "usb/controllers" }.count

        #expect(await model.quitPlan(choice: .shutDown) == .run(.shutDown))

        #expect(machine.guest.answered.filter { $0 == "usb/controllers" }.count == asked)
        machine.guest.holdsUSBControllers = false
        machine.finish(with: .stopped)
        await run.value
    }
}
