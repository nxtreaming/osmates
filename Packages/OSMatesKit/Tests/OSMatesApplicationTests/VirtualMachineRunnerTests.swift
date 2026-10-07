import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct VirtualMachineRunnerTests {
    let spec = Fixtures.spec()
    let engine = FakeEngine()

    func makeRunner(_ coordinator: FakeWorkerCoordinator) -> VirtualMachineRunner {
        VirtualMachineRunner(id: spec.id, worker: 77, coordinator: coordinator, engine: engine)
    }

    /// Waits until `condition` holds, for checks against work that runs in another task.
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
}
