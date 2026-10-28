import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0078: a network that does not start fails its machine with the host's reason, a worker's reports count only
// while it is the machine's, and a start once without a network.
extension VirtualMachineSupervisorTests {
    static let hung = HostNetworkProblem(step: .sharedNetwork, cause: .noAnswer(afterMilliseconds: 8000))

    func states(of id: VirtualMachineID, in supervisor: VirtualMachineSupervisor) async throws -> [String] {
        try await supervisor.events(after: nil, of: id.description, waiting: .zero).compactMap { event in
            if case .state(let state, _) = event.kind { state.rawValue } else { nil }
        }
    }

    @Test func aCheckInWhoseSharedNetworkFailsLeavesTheMachineFailedWithTheProblem() async throws {
        let supervisor = makeSupervisor()
        networks.fail(with: NetworkSetupError(Self.hung))
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)

        do {
            _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
            Issue.record("the check-in succeeded")
        } catch ServiceError.networkUnavailable(_, let problem) {
            #expect(problem.step == .sharedNetwork && problem.firewall.count == 2 && problem.internet != nil)
        }
        launcher.exit(4242)
        let status = try #require(try await supervisor.virtualMachines().first { $0.id == spec.id })
        #expect(status.state == .failed)
        #expect(status.failure?.code == "networkUnavailable")
        #expect(status.failure?.problem.description.contains("did not answer within 8 seconds") == true)
        #expect(status.detail == status.failure?.description)
        #expect(try await states(of: spec.id, in: supervisor) == ["starting", "failed"])
    }

    @Test func aRejoinWhoseNetworkFailsKeepsTheMachineAndTheNextOneLeasesIt() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        networks.fail(with: NetworkSetupError(Self.hung))

        let first = try await supervisor.rejoin(
            MachineAssignment(spec: spec), state: .running, worker: 4242, control: control)
        #expect(first.sharedNetwork == nil && first.networkProblem?.step == .sharedNetwork)
        #expect(try await supervisor.virtualMachines().first { $0.id == spec.id }?.state == .running)

        networks.succeed()
        let second = try await supervisor.rejoin(first, state: .running, worker: 4242, control: control)
        #expect(second.sharedNetwork != nil && second.networkProblem == nil)
    }

    @Test func aReportFromAnotherWorkerChangesNothing() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(WorkerReport(.running, worker: 4242), for: spec.id)

        try await supervisor.report(WorkerReport(.failed, detail: "late", worker: 31), for: spec.id)

        #expect(try await supervisor.virtualMachines().first { $0.id == spec.id }?.state == .running)
    }

    // A worker whose machine is still starting ends with it; the next start waits for it to be gone.
    @Test func aStartWaitsForAWorkerThatSaidItEnds() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(
            WorkerReport(.failed, detail: "not started", worker: 4242, endsWorker: true), for: spec.id)
        launcher.exit(4242, after: .milliseconds(100))
        launcher.nextWorker = 4243

        let status = try await supervisor.start(spec)

        #expect(status.state == .starting)
        #expect(launcher.launched == [spec.id, spec.id])
    }

    @Test func aStartGivesUpOnAWorkerThatDoesNotEnd() async throws {
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100,
            version: "1.0", timing: VirtualMachineSupervisor.Timing(endingWorkerWait: .milliseconds(50)))
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(
            WorkerReport(.failed, detail: "not started", worker: 4242, endsWorker: true), for: spec.id)

        await #expect(throws: ServiceError.previousWorkerRunning(spec.name, worker: 4242)) {
            try await supervisor.start(spec)
        }
        #expect(launcher.launched == [spec.id])
    }

    // Once it is gone, its process identifier may be another process's, which no later start waits for.
    @Test func aStartForgetsAWorkerThatEnded() async throws {
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100, version: "1.0",
            timing: VirtualMachineSupervisor.Timing(endingWorkerWait: .milliseconds(50)))
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(
            WorkerReport(.failed, detail: "not started", worker: 4242, endsWorker: true), for: spec.id)
        launcher.exit(4242)
        _ = try await supervisor.virtualMachines()
        launcher.exit(4242, after: .seconds(60))
        launcher.nextWorker = 4243

        _ = try await supervisor.start(spec)

        #expect(launcher.launched == [spec.id, spec.id])
    }

    @Test func theNextStartClearsTheNetworkProblem() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(
            WorkerReport(.failed, detail: Self.hung.description, startFailure: .network(Self.hung), worker: 4242),
            for: spec.id)
        #expect(
            try await supervisor.virtualMachines().first { $0.id == spec.id }?.failure
                == ServiceError.networkUnavailable(machine: nil, Self.hung).explanation)
        launcher.exit(4242)

        let status = try await supervisor.start(spec)

        #expect(status.failure == nil)
    }

    @Test func startsOnceWithoutTheNetworkAndKeepsItInTheConfiguration() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)

        _ = try await supervisor.startMachine(named: machine.name, options: StartOptions(withoutNetwork: true))

        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        #expect(assignment.spec.network == nil)
        #expect(try await store.machines().first { $0.id == machine.id }?.network != nil)
    }

    @Test func memoryOfARunWithoutTheNetworkRestoresWithoutIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.startMachine(named: machine.name, options: StartOptions(withoutNetwork: true))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)

        let snapshot = try await supervisor.createSnapshot(of: machine.name, named: "off", includingMemory: true)
        #expect(snapshot.withoutNetwork)

        let revert = Task { try await supervisor.revert(machine.name, to: "off") }
        while control.powerOffCount == 0 { await Task.yield() }
        launcher.exit(7)
        _ = try await revert.value
        let assignment = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        #expect(assignment.spec.network == nil && assignment.spec.savedState != nil)
    }

    @Test func memoryOfARunWithItsNetworkRestoresWithIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)

        let snapshot = try await supervisor.createSnapshot(of: machine.name, named: "on", includingMemory: true)

        #expect(!snapshot.withoutNetwork)
    }
}
