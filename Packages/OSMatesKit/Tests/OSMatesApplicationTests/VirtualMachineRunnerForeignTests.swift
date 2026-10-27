import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0093 point 14: a worker holds its library machine's bundle, and one whose osmatesd is of another build keeps its
// machine until `end` or the person's quit.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerForeignTests {
    let engine = FakeEngine()
    let suspensions = FakeSuspensionStore()
    let lock = FakeBundleLock()
    let bundleLock = URL(filePath: "/machines/dev.osmate/worker.lock")
    let place = SuspensionFiles(url: URL(filePath: "/machines/dev.osmate/suspended", directoryHint: .isDirectory))
    let spec: VirtualMachineSpec
    static let daemon = ServiceIdentity(
        build: AppBuild(version: "0.2.99", signature: "bbbb2222", engine: "e1"),
        application: "/Applications/OSMates.app", processIdentifier: 600, phase: .serving)

    init() {
        var spec = Fixtures.spec(name: "dev")
        spec.suspension = place.url
        self.spec = spec
    }

    var assignment: MachineAssignment {
        MachineAssignment(spec: spec, lock: bundleLock)
    }

    func makeRunner(_ coordinator: FakeWorkerCoordinator) -> VirtualMachineRunner {
        VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, foreignLink: coordinator, engine: engine,
            hostNetwork: FakeHostNetwork(),
            bundleLock: lock, retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(200), agentLostAfter: .milliseconds(100),
                unresponsiveAfter: .milliseconds(200), snapshotShownAfter: .seconds(30), snapshotWait: .seconds(1),
                suspendFlush: .milliseconds(300)),
            guestAgents: .success(FakeGuestAgent.packages), suspensions: suspensions,
            build: AppBuild(version: "0.2.0", signature: "aaaa1111", engine: "e1"))
    }

    func running() async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = makeRunner(coordinator)
        let assignment = assignment
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        return (runner, try #require(engine.machines.last), run, coordinator)
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    @Test func holdsTheLibraryBundleLockBeforeItBuildsTheMachine() async throws {
        engine.holdMachines()
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = makeRunner(coordinator)
        let assignment = assignment
        let run = Task { await runner.run(assignment) }

        try await eventually { !lock.acquisitions.isEmpty }
        #expect(engine.machines.isEmpty)
        let holder = try #require(lock.acquisitions.first)
        #expect(holder.file == bundleLock)
        #expect(holder.holder == WorkerLock(pid: 77, build: "0.2.0 (aaaa1111)", machine: spec.id, name: "dev"))
        engine.releaseMachines()
        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.finish(with: .stopped)
        await run.value
        #expect(await lock.holder(at: bundleLock) == nil, "a library machine's lock goes with its run")
    }

    @Test func failsWithTheHolderWhenTheLockIsHeld() async throws {
        lock.setHolder(WorkerLock(pid: 900, build: "0.1.0 (cccc3333)"), at: bundleLock)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)

        await makeRunner(coordinator).run(assignment)

        #expect(
            coordinator.reports == [
                .init(
                    state: .failed, detail: "Another worker (process 900, OSMates 0.1.0 (cccc3333)) holds dev's bundle."
                )
            ])
        #expect(engine.machines.isEmpty)
    }

    @Test func anOtherBuildRejoinAnnouncesAndServesEnd() async throws {
        let (runner, machine, run, coordinator) = try await running()
        try await eventually { await runner.agentStatus().guest != nil }
        coordinator.refuseRejoins(with: .otherBuild(Self.daemon))

        let rejoin = Task { await runner.rejoin() }
        try await eventually { coordinator.servesForeign && !coordinator.announcements.isEmpty }
        let announced = try #require(coordinator.announcements.first)
        #expect(announced.machine == spec.id && announced.pid == 77 && announced.build == "0.2.0 (aaaa1111)")
        #expect(announced.state == .running && announced.refusal == nil && announced.engineRevision == "e1")
        #expect(await runner.reports().first { _ in true }?.otherBuild == "0.2.99")

        try await coordinator.end(.suspend)
        await run.value
        await rejoin.value

        #expect(machine.suspends == [place.staged.url])
        #expect(suspensions.suspensions[place.url] != nil)
        #expect(await runner.stopEndsWorker)
        #expect(coordinator.announcements.last?.state == .suspended)
    }

    @Test func endShutDownShutsDown() async throws {
        let (runner, machine, run, coordinator) = try await running()
        coordinator.refuseRejoins(with: .otherBuild(Self.daemon))
        let rejoin = Task { await runner.rejoin() }
        try await eventually { coordinator.servesForeign }

        try await coordinator.end(.shutDown)
        machine.finish(with: .stopped)
        await run.value
        await rejoin.value

        #expect(machine.suspends.isEmpty)
        #expect(await runner.stopEndsWorker)
    }

    @Test func aRefusedSuspendAnswersRefusedAndRunsOn() async throws {
        engine.memorySaving = .unsupported("Virtualization.framework cannot save this machine's configuration")
        let (runner, machine, run, coordinator) = try await running()
        // The runner learns what the machine saves after it reports running.
        try await eventually { await runner.suspendRefusal()?.description.contains("cannot save") == true }
        coordinator.refuseRejoins(with: .otherBuild(Self.daemon))
        let rejoin = Task { await runner.rejoin() }
        try await eventually { coordinator.servesForeign }

        await #expect(throws: ServiceError.self) { try await coordinator.end(.suspend) }

        #expect(await machine.isRunning)
        try await eventually { coordinator.announcements.last?.refusal?.contains("cannot save") == true }
        machine.finish(with: .stopped)
        await run.value
        await rejoin.value
    }

    @Test func aStoppedMachinesWorkerQuits() async throws {
        let (runner, machine, run, coordinator) = try await running()
        machine.finish(with: .stopped)
        await run.value
        coordinator.refuseRejoins(with: .otherBuild(Self.daemon))

        await runner.rejoin()

        #expect(!coordinator.servesForeign && coordinator.announcements.isEmpty)
    }

    @Test func anInstallationEndsAsWithoutADaemon() async throws {
        let installing = MachineAssignment(
            spec: spec, lock: URL(filePath: "/machines/.dev.creating/worker.lock"),
            installation: MachineAssignment.Installation())
        let coordinator = FakeWorkerCoordinator(assignment: installing)
        let runner = makeRunner(coordinator)
        _ = try await runner.checkIn()
        let run = Task { await runner.run(installing) }
        try await eventually { coordinator.reportedStates == [.running] }
        coordinator.refuseRejoins(with: .otherBuild(Self.daemon))

        await runner.rejoin()
        await run.value

        #expect(!coordinator.servesForeign && coordinator.announcements.isEmpty)
        #expect(engine.machines.first?.stopRequests == 0, "turned off as when no osmatesd takes it back")
    }

    @Test func theDaemonOfItsOwnBuildAgainTakesItBack() async throws {
        let (runner, machine, run, coordinator) = try await running()
        coordinator.refuseRejoins(with: .otherBuild(Self.daemon))
        let rejoin = Task { await runner.rejoin() }
        try await eventually { coordinator.servesForeign }

        coordinator.acceptRejoins()
        await rejoin.value

        #expect(!coordinator.servesForeign && coordinator.answeredRejoins.count == 1)
        #expect(!(await runner.stopEndsWorker))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func servesSuspendRefusal() async throws {
        let (runner, machine, run, _) = try await running()

        #expect(try await (runner as any MachineControl).suspendRefusal() == nil)
        machine.finish(with: .stopped)
        await run.value
        #expect(try await (runner as any MachineControl).suspendRefusal() == .notRunning)
    }
}
