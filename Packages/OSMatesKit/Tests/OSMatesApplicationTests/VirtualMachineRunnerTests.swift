import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct VirtualMachineRunnerTests {
    let spec = Fixtures.spec()
    let engine = FakeEngine()

    func makeRunner(_ coordinator: FakeWorkerCoordinator, guestAgentWait: Duration = .seconds(10))
        -> VirtualMachineRunner
    {
        VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, retryDelays: [.milliseconds(1)],
            guestAgentWait: guestAgentWait)
    }

    func eventually(_ condition: () async -> Bool) async throws {
        for _ in 0..<100 where !(await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    @Test func checkInPassesTheWorkerProcessIdentifier() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let assignment = try await makeRunner(coordinator).checkIn()

        #expect(assignment.spec == spec)
        #expect(coordinator.checkIns == [77])
    }

    @Test func reportsRunningAndThenStoppedWhenTheGuestShutsDown() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)

        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.finish(with: .stopped)
        await run.value

        #expect(coordinator.reportedStates == [.running, .stopped])
    }

    @Test func passesTheSharedNetworkLeaseToTheEngine() async throws {
        let lease = NetworkLease(networkName: "lab")
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec, sharedNetwork: lease))
        let runner = makeRunner(coordinator)

        let run = Task { await runner.run(MachineAssignment(spec: spec, sharedNetwork: lease)) }
        try await eventually { !engine.machines.isEmpty }
        #expect(engine.machines.first?.sharedNetwork == lease)
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func reportsAFailureToBuildTheMachine() async {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        engine.fail(with: TestFailure())

        await makeRunner(coordinator).run(MachineAssignment(spec: spec))

        #expect(coordinator.reports == [.init(state: .failed, detail: "simulated failure")])
    }

    @Test func reportsALostNetworkWithoutStopping() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)

        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.emit(.networkLost("bridge removed"))
        try await eventually { coordinator.reports.count == 2 }
        engine.machines.first?.finish(with: .stopped)
        await run.value

        #expect(coordinator.reports[1] == .init(state: .running, detail: "Network connection lost: bridge removed"))
    }

    @Test func shutDownAsksTheGuestFirst() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(engine.machines.first?.stopRequests == 1)
        #expect(coordinator.reportedStates.prefix(2) == [.running, .stopping])
        #expect(coordinator.reportedStates.last == .stopped)
    }

    @Test func shutDownStopsAGuestThatIgnoresTheRequest() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.ignoreStopRequests()

        await runner.shutDown(timeout: .milliseconds(200))
        await run.value

        #expect(await engine.machines.first?.isRunning == false)
        #expect(coordinator.reportedStates.last == .stopped)
    }

    @Test func rejoinTellsTheSupervisorTheCurrentState() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        await runner.rejoin()

        #expect(coordinator.rejoins.map(\.state) == [.running])
        #expect(coordinator.rejoins.map(\.worker) == [77])
        #expect(engine.machines.first?.reconnections.isEmpty == true)
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func rejoinMovesTheMachineToTheNewSharedNetwork() async throws {
        let lease = NetworkLease(networkName: "lab")
        let replacement = NetworkLease(networkName: "lab")
        let assignment = MachineAssignment(spec: spec, sharedNetwork: lease)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        coordinator.replaceSharedNetwork(with: replacement)
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }

        await runner.rejoin()
        await runner.rejoin()

        #expect(engine.machines.first?.reconnections == [replacement])
        #expect(coordinator.rejoins.map(\.sharedNetwork) == [lease, replacement])
        #expect(coordinator.reports.last?.detail == "Joined a new shared network after osmatesd restarted.")
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func rejoinRetriesUntilTheSupervisorAnswers() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        coordinator.failNextRejoins(3)
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        await runner.rejoin()

        #expect(coordinator.rejoins.count == 4)
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func rejoinGivesUpOnceTheMachineHasStopped() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.finish(with: .stopped)
        await run.value

        coordinator.failNextRejoins(.max)
        await runner.rejoin()

        #expect(coordinator.rejoins.isEmpty)
    }

    @Test func checkInHandsTheRunnerToTheSupervisor() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)

        _ = try await runner.checkIn()

        #expect(coordinator.control as? VirtualMachineRunner === runner)
    }

    @Test func forwardsScreenshotsAndInputToTheMachine() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        let screenshot = try await runner.screenshot()
        try await runner.perform([.press(Keystroke(.return))])

        #expect(screenshot.width == 800)
        #expect(engine.machines.first?.performed == [.press(Keystroke(.return))])
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func reportsEngineFailuresAsServiceErrors() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        await #expect(throws: ServiceError.self) { try await runner.screenshot() }
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    // MARK: - Guest agent

    func runningMachine(_ spec: VirtualMachineSpec? = nil, guestAgentWait: Duration = .seconds(10)) async throws
        -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>)
    {
        let spec = spec ?? self.spec
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator, guestAgentWait: guestAgentWait)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.first)
        return (runner, machine, run)
    }

    @Test func runsGuestRequestsOverOneAgentConnection() async throws {
        let (runner, machine, run) = try await runningMachine()

        let result = try await runner.run(GuestCommand(["uname", "-a"]))
        try await runner.writeFile(GuestFileWrite(path: "/tmp/note", offset: 0, data: Data("hi".utf8), truncates: true))
        let chunk = try await runner.readFile("/tmp/note", offset: 0, length: 10)

        #expect(result.exitCode == 0)
        #expect(machine.guest.commands.map(\.arguments) == [["uname", "-a"]])
        #expect(chunk == GuestFileChunk(data: Data("hi".utf8), isEnd: true))
        #expect(machine.guestAgentConnections == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func waitsForTheAgentWhileTheGuestBoots() async throws {
        let (runner, machine, run) = try await runningMachine()
        machine.refuseGuestAgentConnections(2)

        _ = try await runner.run(GuestCommand(["true"]))

        #expect(machine.guestAgentConnections == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func givesUpOnAGuestWithoutAnAgent() async throws {
        let (runner, machine, run) = try await runningMachine(guestAgentWait: .milliseconds(100))
        machine.refuseGuestAgentConnections(.max)

        await #expect {
            try await runner.run(GuestCommand(["true"]))
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func connectsAgainAfterTheConnectionCloses() async throws {
        let (runner, machine, run) = try await runningMachine()
        _ = try await runner.run(GuestCommand(["true"]))

        machine.guest.disconnect()
        _ = try await runner.run(GuestCommand(["true"]))

        #expect(machine.guestAgentConnections == 2)
        #expect(machine.guest.commands.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func setsTheClockOfARestoredMachine() async throws {
        var spec = spec
        spec.savedState = URL(filePath: "/tmp/state.vzvmsave")
        let before = Date.now
        let (_, machine, run) = try await runningMachine(spec)

        try await eventually { machine.guest.clockSettings.count == 1 }
        #expect(try #require(machine.guest.clockSettings.first) >= before)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func cannotBeControlledBeforeTheMachineRuns() async {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))

        await #expect(throws: ServiceError.workerNotReady(spec.id)) { try await makeRunner(coordinator).screenshot() }
    }
}
