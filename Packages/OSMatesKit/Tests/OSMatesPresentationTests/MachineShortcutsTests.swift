import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Synchronization
import Testing

// The App Intents' logic over the real supervisor and job queue with fakes (ADR-0180).
@Suite(.timeLimit(.minutes(1))) struct MachineShortcutsTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl()
    let networks = FakeNetworkProvider()
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let service: ForwardingService
    let asker = AskerRecorder()

    static let timing = MachineShortcuts.Timing(
        shutdownWait: .seconds(5), startingWait: .seconds(5), agentWait: .seconds(1), eventWait: .milliseconds(50),
        jobWait: .seconds(1))

    init() {
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(),
            progressInterval: .milliseconds(10))
        service = ForwardingService(supervisor)
    }

    func shortcuts(
        agent: FakeLaunchAgentControl = FakeLaunchAgentControl(), commandLaunch: Bool = false,
        timing: MachineShortcuts.Timing = Self.timing
    ) -> MachineShortcuts {
        MachineShortcuts(
            service: service, jobs: jobs, agent: agent, isOnReadOnlyVolume: false, isCommandLaunch: commandLaunch,
            timing: timing)
    }

    func machine(_ name: String = "dev") async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    func run(_ machine: MachineConfiguration, worker: Int32 = 7) async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func startJobs() async throws -> Int {
        try await jobs.jobs().filter { $0.kind == .startMachine }.count
    }

    // MARK: - Machines

    @Test func listsTheLibrarysMachinesInItsOrder() async throws {
        _ = try await machine("m10")
        _ = try await machine("m9")
        _ = try await supervisor.cloneMachine(CloneRequest(source: "m9", name: "scratch", isEphemeral: true))
        let shortcuts = shortcuts()

        let machines = try await shortcuts.machines()
        #expect(machines.map(\.name) == ["m9", "m10", "scratch"])
        #expect(machines.map(\.system) == [.linux, .linux, .linux])
        #expect(try await shortcuts.suggestedMachines().map(\.name) == ["m9", "m10"])
    }

    @Test func findsMachinesByIdentifierAndName() async throws {
        let dev = try await machine("dev")
        let dev2 = try await machine("dev2")
        let shortcuts = shortcuts()

        #expect(try await shortcuts.machines(matching: "DEV").map(\.name) == ["dev"])
        #expect(try await shortcuts.machines(matching: "ev").map(\.name) == ["dev", "dev2"])
        #expect(
            try await shortcuts.machines(for: [dev2.id, VirtualMachineID(), dev.id]).map(\.name) == ["dev2", "dev"])
    }

    @Test func queriesSayWhyTheServiceIsOff() async throws {
        _ = try await machine()
        let shortcuts = shortcuts(agent: FakeLaunchAgentControl(status: .notRegistered))

        await #expect(throws: ShortcutFailure.explained(BackgroundServiceProblem.notRegistered, opensApp: true)) {
            try await shortcuts.machines()
        }
        await #expect(throws: ShortcutFailure.self) { try await shortcuts.machines(matching: "dev") }
        #expect(service.callCount == 0)
    }

    // MARK: - Start

    @Test func startsAStoppedMachineAndWaitsUntilItRuns() async throws {
        let dev = try await machine()
        let shortcuts = shortcuts()
        let asker = asker.asker

        let starting = Task {
            try await shortcuts.start(dev.id, opensWindow: false, until: .running, asking: asker)
        }
        try await eventually { launcher.launched == [dev.id] }
        let assignment = try await supervisor.checkIn(dev.id, worker: 7, control: control)
        #expect(assignment.opensWindow == false)
        try await supervisor.report(.running, detail: nil, for: dev.id)
        let done = try await starting.value

        #expect(done.outcome == .started && done.machine.condition.phase == .running)
        #expect(try await startJobs() == 1)
    }

    @Test func resumesASuspendedMachine() async throws {
        let dev = try await machine()
        await store.suspend(dev.id, Self.suspension)
        let shortcuts = shortcuts()
        let asker = asker.asker

        let starting = Task { try await shortcuts.start(dev.id, opensWindow: true, until: .running, asking: asker) }
        try await eventually { launcher.launched == [dev.id] }
        _ = try await supervisor.checkIn(dev.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: dev.id)

        #expect(try await starting.value.outcome == .resumed)
    }

    @Test func aRunningMachineIsLeftAloneUnlessItsAgentIsAwaited() async throws {
        let dev = try await machine()
        try await run(dev)
        let shortcuts = shortcuts()

        let running = try await shortcuts.start(dev.id, opensWindow: true, until: .running, asking: asker.asker)
        #expect(running.outcome == .alreadyRunning)
        let agent = try await shortcuts.start(dev.id, opensWindow: true, until: .agent, asking: asker.asker)
        #expect(agent.outcome == .agentAnswers)

        #expect(try await startJobs() == 0 && service.calls("startMachine") == 0)
        #expect(launcher.launched == [dev.id])
    }

    @Test func followsAMachineStillStarting() async throws {
        let dev = try await machine()
        _ = try await supervisor.startMachine(named: "dev")
        let shortcuts = shortcuts()
        let asker = asker.asker

        let starting = Task { try await shortcuts.start(dev.id, opensWindow: true, until: .running, asking: asker) }
        try await Task.sleep(for: .milliseconds(150))
        _ = try await supervisor.checkIn(dev.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: dev.id)

        #expect(try await starting.value.outcome == .started)
        #expect(try await startJobs() == 0 && launcher.launched == [dev.id])
    }

    @Test func saysAPausedOrStoppingMachineIsUnderway() async throws {
        let dev = try await machine()
        try await run(dev)
        let shortcuts = shortcuts()
        try await supervisor.report(.paused, detail: PauseReason.person.description, pauseReason: .person, for: dev.id)

        #expect(
            try await shortcuts.start(dev.id, opensWindow: true, until: .running, asking: asker.asker).outcome
                == .paused)
        try await supervisor.report(.stopping, detail: nil, for: dev.id)
        #expect(
            try await shortcuts.start(dev.id, opensWindow: true, until: .running, asking: asker.asker).outcome
                == .shuttingDown)
        #expect(try await startJobs() == 0)
    }

    // Start Without Network runs the start once more; the person's choice comes from the failure's own actions.
    @Test func aNetworkThatDoesNotStartOffersStartWithoutNetwork() async throws {
        let dev = try await machine()
        let shortcuts = shortcuts()
        let asker = asker.asker

        let starting = Task { try await shortcuts.start(dev.id, opensWindow: true, until: .running, asking: asker) }
        try await eventually { launcher.launched == [dev.id] }
        _ = try await supervisor.checkIn(dev.id, worker: 7, control: control)
        let hung = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000))
        launcher.nextWorker = 8
        try await supervisor.report(.failed, detail: hung.description, startFailure: .network(hung), for: dev.id)
        launcher.exit(7)
        try await eventually { launcher.launched.count == 2 }
        let assignment = try await supervisor.checkIn(dev.id, worker: 8, control: control)
        #expect(assignment.spec.network == nil)
        try await supervisor.report(.running, detail: nil, for: dev.id)

        #expect(try await starting.value.outcome == .started)
        #expect(self.asker.offered == [[.start(machine: "dev", withoutNetwork: true, queue: false)]])
    }

    @Test func aRefusedStartSaysWhyWithTheEngine() async throws {
        let dev = try await machine()
        let volume = "5C4D2E3F-0000-4000-8000-000000000002"
        await store.addVolume(MachineVolume(id: volume, name: "Archive", isStartup: false))
        await store.place(dev.id, onVolume: volume)
        await store.detach(volume)
        let shortcuts = shortcuts()

        do {
            _ = try await shortcuts.start(dev.id, opensWindow: true, until: .running, asking: asker.asker)
            Issue.record("an offline machine started")
        } catch ShortcutFailure.refused(.start, .phase(.offline), _) {
        }
        #expect(launcher.launched.isEmpty && asker.offered.isEmpty)
    }

    // MARK: - Shut Down and Force Stop

    @Test func shutsDownAndWaitsUntilOff() async throws {
        let dev = try await machine()
        try await run(dev)
        let shortcuts = shortcuts()
        let asker = asker.asker

        let stopping = Task { try await shortcuts.shutDown(dev.id, asking: asker) }
        try await eventually { control.stopCount == 1 }
        try await supervisor.report(.stopped, detail: nil, for: dev.id)

        #expect(try await stopping.value.outcome == .shutDown)
        #expect(service.calls("stop") == 1 && service.calls("forceStop") == 0)
    }

    @Test func saysAShutdownIsStillUnderway() async throws {
        let dev = try await machine()
        try await run(dev)
        var timing = Self.timing
        timing.shutdownWait = .milliseconds(300)
        let shortcuts = shortcuts(timing: timing)
        let wait = ShutdownWait(work: .installingUpdates, percent: 40, since: .now)
        try await supervisor.report(.stopping, detail: "Windows is installing updates", shutdownWait: wait, for: dev.id)

        let done = try await shortcuts.shutDown(dev.id, asking: asker.asker)

        #expect(done.outcome == .stillShuttingDown(wait))
        #expect(service.calls("stop") == 0, "a machine already shutting down gets no second request")
    }

    @Test func shutDownOfAHeldMachineAsksAsForceStop() async throws {
        let dev = try await machine()
        try await run(dev)
        let shortcuts = shortcuts()
        try await supervisor.report(
            .paused, detail: "full", pauseReason: .volumeFull(path: "/m/disk.img"), for: dev.id)

        asker.declinesForceStop()
        await #expect(throws: DeclinedForceStop.self) { try await shortcuts.shutDown(dev.id, asking: asker.asker) }
        #expect(asker.questions == [.powerCut] && service.calls("forceStop") == 0 && service.calls("stop") == 0)

        asker.confirmsForceStop()
        let asker = asker.asker
        let forcing = Task { try await shortcuts.shutDown(dev.id, asking: asker) }
        try await eventually { service.calls("forceStop") == 1 }
        try await supervisor.report(.stopped, detail: nil, for: dev.id)
        #expect(try await forcing.value.outcome == .forcedOff)
    }

    @Test func forceStopAsksWithTheLibrarysWarning() async throws {
        let dev = try await machine()
        try await run(dev)
        let shortcuts = shortcuts()
        let wait = ShutdownWait(work: .shuttingDown, since: .now)
        try await supervisor.report(.stopping, detail: nil, shutdownWait: wait, for: dev.id)

        asker.declinesForceStop()
        await #expect(throws: DeclinedForceStop.self) { try await shortcuts.forceStop(dev.id, asking: asker.asker) }
        #expect(asker.questions == [.shutdown] && service.calls("forceStop") == 0)
    }

    @Test func leavesAMachineThatIsOffAlone() async throws {
        let dev = try await machine()
        let held = try await machine("held")
        await store.suspend(held.id, Self.suspension)
        let shortcuts = shortcuts()

        #expect(try await shortcuts.shutDown(dev.id, asking: asker.asker).outcome == .notRunning)
        #expect(try await shortcuts.forceStop(dev.id, asking: asker.asker).outcome == .notRunning)
        #expect(try await shortcuts.suspend(dev.id, asking: asker.asker).outcome == .notRunning)
        #expect(try await shortcuts.shutDown(held.id, asking: asker.asker).outcome == .keepsItsMemory)
        #expect(try await shortcuts.forceStop(held.id, asking: asker.asker).outcome == .keepsItsMemory)
        #expect(try await shortcuts.suspend(held.id, asking: asker.asker).outcome == .alreadySuspended)

        #expect(service.calls("stop") == 0 && service.calls("forceStop") == 0 && service.calls("suspendMachine") == 0)
        #expect(asker.questions.isEmpty)
        #expect(try await supervisor.info(of: "held").status.state == .suspended)
    }

    // MARK: - Suspend

    @Test func suspendsAndSaysWhyWhenItCannot() async throws {
        let dev = try await machine()
        try await run(dev)
        let shortcuts = shortcuts()

        do {
            _ = try await shortcuts.suspend(dev.id, asking: asker.asker)
            Issue.record("a worker that cannot save suspended")
        } catch ShortcutFailure.refused(.suspend, .cannotSuspendNow, _) {
        }
        #expect(control.suspendCount == 0)

        try await supervisor.record(.suspendable(true), for: dev.id)
        let asker = asker.asker
        let suspending = Task { try await shortcuts.suspend(dev.id, asking: asker) }
        try await eventually { control.suspendCount == 1 }
        await store.suspend(dev.id, Self.suspension)
        try await supervisor.report(WorkerReport(.suspended, worker: 7, suspension: Self.suspension), for: dev.id)

        #expect(try await suspending.value.outcome == .suspended)
    }

    @Test func aTemporaryMachineIsNotSuspended() async throws {
        _ = try await machine()
        let clone = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "scratch", isEphemeral: true))
        _ = try await supervisor.startMachine(named: "scratch")
        _ = try await supervisor.checkIn(clone.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: clone.id)
        try await supervisor.record(.suspendable(true), for: clone.id)

        do {
            _ = try await shortcuts().suspend(clone.id, asking: asker.asker)
            Issue.record("a temporary machine suspended")
        } catch ShortcutFailure.refused(.suspend, .origin(.temporary), _) {
        }
        #expect(control.suspendCount == 0)
    }

    // MARK: - Take Snapshot

    @Test func takesASnapshotWithItsNameOrTheDate() async throws {
        let dev = try await machine()
        let shortcuts = shortcuts()

        let named = try await shortcuts.takeSnapshot(
            of: dev.id, named: "clean", includingMemory: true, asking: asker.asker)
        let dated = try await shortcuts.takeSnapshot(
            of: dev.id, named: "  ", includingMemory: true, asking: asker.asker)

        guard case .snapshot(let clean) = named.outcome, case .snapshot(let date) = dated.outcome else {
            Issue.record("\(named.outcome) \(dated.outcome)")
            return
        }
        #expect(clean.name == "clean" && !clean.includesMemory, "a stopped machine has no memory to save")
        #expect(!date.name.trimmingCharacters(in: .whitespaces).isEmpty && date.name != "clean")
    }

    @Test func aRefusedMemoryOffersTakeWithoutMemory() async throws {
        let dev = try await machine()
        try await run(dev)
        control.memorySnapshotRefusal = .memoryNotSaved("dev", reason: "the volume has no room for it")
        let shortcuts = shortcuts()

        let done = try await shortcuts.takeSnapshot(
            of: dev.id, named: "before", includingMemory: true, asking: asker.asker)

        #expect(asker.offered == [[.snapshotWithoutMemory(machine: "dev")]])
        guard case .snapshot(let record) = done.outcome else {
            Issue.record("\(done.outcome)")
            return
        }
        #expect(record.name == "before" && !record.includesMemory)
    }

    @Test func aNameInUseIsOsmatesdsRefusal() async throws {
        let dev = try await machine()
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        do {
            _ = try await shortcuts().takeSnapshot(
                of: dev.id, named: "clean", includingMemory: false, asking: asker.asker)
            Issue.record("a second snapshot took the name")
        } catch ShortcutFailure.explained(let explanation, false) {
            #expect(explanation.code == "snapshotNameInUse")
        }
        #expect(asker.offered.isEmpty)
    }

    // MARK: - The background service

    @Test func asksToOpenOSMatesWhileTheServiceIsOff() async throws {
        let dev = try await machine()

        await #expect(throws: ShortcutFailure.explained(BackgroundServiceProblem.notRegistered, opensApp: true)) {
            try await shortcuts(agent: FakeLaunchAgentControl(status: .notRegistered)).start(
                dev.id, opensWindow: true, until: .running, asking: asker.asker)
        }
        #expect(asker.openedApp == [BackgroundServiceProblem.notRegistered] && service.callCount == 0)

        let approval = BackgroundServiceProblem.waitingForApproval.explanation
        await #expect(throws: ShortcutFailure.explained(approval, opensApp: false)) {
            try await shortcuts(agent: FakeLaunchAgentControl(status: .requiresApproval)).shutDown(
                dev.id, asking: asker.asker)
        }
        #expect(asker.offered == [[.openLoginItems]] && asker.opened == [.openLoginItems])
        #expect(service.callCount == 0 && launcher.launched.isEmpty)
    }

    @Test func nobodyAnsweringFailsWithTheWords() async throws {
        let dev = try await machine()
        asker.answersNobody()

        await #expect(throws: ShortcutFailure.self) {
            try await shortcuts(agent: FakeLaunchAgentControl(status: .notRegistered)).start(
                dev.id, opensWindow: true, until: .running, asking: asker.asker)
        }
        await #expect(throws: ShortcutFailure.self) {
            try await shortcuts(agent: FakeLaunchAgentControl(status: .requiresApproval)).start(
                dev.id, opensWindow: true, until: .running, asking: asker.asker)
        }
        #expect(asker.opened.isEmpty && asker.openedApp.isEmpty)
    }

    @Test func refusesInACommandLaunch() async throws {
        let dev = try await machine()

        await #expect(throws: ShortcutFailure.explained(BackgroundServiceProblem.changing, opensApp: false)) {
            try await shortcuts(commandLaunch: true).suspend(dev.id, asking: asker.asker)
        }
        #expect(service.callCount == 0 && asker.offered.isEmpty && asker.openedApp.isEmpty)
    }

    // MARK: - Rules

    @Test func offersOnlyActionsThatDiscardNothing() {
        let all: Set<RecoveryAction.Kind> = [.start, .snapshotWithoutMemory]
        func offered(_ actions: [RecoveryAction]) -> [RecoveryAction] {
            MachineShortcuts.choices(in: Explanation(problem: "p", actions: actions), retrying: all)
        }
        #expect(offered([.startFromDisk(machine: "dev"), .delete(name: "dev")]).isEmpty)
        #expect(
            offered([.start(machine: "dev", withoutNetwork: true, queue: false), .delete(name: "dev")]) == [
                .start(machine: "dev", withoutNetwork: true, queue: false)
            ])
        #expect(offered([.start(machine: "dev", withoutNetwork: false, queue: false)]).isEmpty, "a retry is no choice")
        #expect(offered([.shutDown(machine: "dev")]).isEmpty)
        #expect(offered([.start(machine: "dev", withoutNetwork: false, queue: true), .openPage(.plans)]).count == 2)
        #expect(
            MachineShortcuts.choices(
                in: Explanation(problem: "p", actions: [.snapshotWithoutMemory(machine: "dev")]), retrying: [.start]
            ).isEmpty)
    }

    @Test func aDeletedMachineIsNotFound() async throws {
        let dev = try await machine()
        try await supervisor.deleteMachine(named: "dev")

        await #expect(throws: ShortcutFailure.notInLibrary) {
            try await shortcuts().shutDown(dev.id, asking: asker.asker)
        }
    }

    @Test func tagsItsRequestsAsShortcuts() async throws {
        let dev = try await machine()
        let shortcuts = shortcuts()

        _ = try await shortcuts.machines()
        _ = try await shortcuts.takeSnapshot(of: dev.id, named: nil, includingMemory: false, asking: asker.asker)
        _ = try await shortcuts.shutDown(dev.id, asking: asker.asker)

        #expect(service.callCount > 0 && service.requestOrigins == [.shortcuts])
    }

    static let suspension = Suspension(
        savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 3 << 30, flushed: true,
        networkPath: .direct, discController: false)
}

// A Free Mac's third machine offers Wait to Start and See Plans, the library's choices (ADR-0164).
@Suite(.timeLimit(.minutes(1))) struct MachineShortcutsEditionTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let service: ForwardingService
    let asker = AskerRecorder()

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            editions: .over(FakeEditionSource(.free(.account))))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(),
            progressInterval: .milliseconds(10))
        service = ForwardingService(supervisor)
    }

    func machine(_ name: String, running worker: Int32? = nil) async throws -> MachineConfiguration {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        if let worker {
            _ = try await supervisor.startMachine(named: name)
            _ = try await supervisor.checkIn(machine.id, worker: worker, control: control)
            try await supervisor.report(.running, detail: nil, for: machine.id)
        }
        return machine
    }

    func shortcuts() -> MachineShortcuts {
        MachineShortcuts(
            service: service, jobs: jobs, agent: FakeLaunchAgentControl(), isOnReadOnlyVolume: false,
            isCommandLaunch: false, timing: MachineShortcutsTests.timing)
    }

    @Test func aThirdMachineWaitsToStartOnceChosen() async throws {
        let first = try await machine("dev1", running: 7)
        _ = try await machine("dev2", running: 8)
        let third = try await machine("dev3")
        let shortcuts = shortcuts()
        let asker = asker.asker

        let starting = Task { try await shortcuts.start(third.id, opensWindow: true, until: .running, asking: asker) }
        try await eventually { self.asker.offered.count == 1 }
        #expect(
            self.asker.offered == [[.start(machine: "dev3", withoutNetwork: false, queue: true), .openPage(.plans)]])
        try await eventually { try await supervisor.info(of: "dev3").status.startWait != nil }
        #expect(!launcher.launched.contains(third.id))

        try await supervisor.report(.stopped, detail: nil, for: first.id)
        try await eventually { launcher.launched.contains(third.id) }
        _ = try await supervisor.checkIn(third.id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: third.id)

        #expect(try await starting.value.outcome == .started)
    }

    @Test func aRefusedPlaceEndsWithTheEditionsWords() async throws {
        _ = try await machine("dev1", running: 7)
        _ = try await machine("dev2", running: 8)
        let third = try await machine("dev3")
        asker.answersNobody()

        do {
            _ = try await shortcuts().start(third.id, opensWindow: true, until: .running, asking: asker.asker)
            Issue.record("a third machine started on Free")
        } catch ShortcutFailure.explained(let explanation, false) {
            #expect(explanation.code == "editionMachineLimit")
        }
        #expect(!launcher.launched.contains(third.id))
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }
}

struct DeclinedForceStop: Error {}

struct NobodyAnswers: Error {}

// The person's answers, as the app's dialogs would give them.
final class AskerRecorder: Sendable {
    private struct State {
        var offered: [[RecoveryAction]] = []
        var questions: [StopPolicy.ForceStopWarning] = []
        var opened: [RecoveryAction] = []
        var openedApp: [Explanation] = []
        var confirms = true
        var answers = true
    }

    private let state = Mutex(State())

    var offered: [[RecoveryAction]] { state.withLock { $0.offered } }
    var questions: [StopPolicy.ForceStopWarning] { state.withLock { $0.questions } }
    var opened: [RecoveryAction] { state.withLock { $0.opened } }
    var openedApp: [Explanation] { state.withLock { $0.openedApp } }

    func declinesForceStop() { state.withLock { $0.confirms = false } }
    func confirmsForceStop() { state.withLock { $0.confirms = true } }
    func answersNobody() { state.withLock { $0.answers = false } }

    // The first choice, as a click on the dialog's first button.
    var asker: MachineShortcuts.Asker {
        MachineShortcuts.Asker(
            choose: { _, choices in
                try self.state.withLock { state in
                    guard state.answers else { throw NobodyAnswers() }
                    state.offered.append(choices)
                    return choices.first
                }
            },
            confirmForceStop: { _, warning in
                try self.state.withLock { state in
                    state.questions.append(warning)
                    guard state.confirms else { throw DeclinedForceStop() }
                }
            },
            openApp: { explanation in
                try self.state.withLock { state in
                    guard state.answers else { throw NobodyAnswers() }
                    state.openedApp.append(explanation)
                }
            },
            open: { action in
                self.state.withLock { $0.opened.append(action) }
            })
    }
}
