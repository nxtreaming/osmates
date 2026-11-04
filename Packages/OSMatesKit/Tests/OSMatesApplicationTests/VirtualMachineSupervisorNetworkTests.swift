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

// ADR-0148: one name, one kind, and a network lives while a machine uses it.
extension VirtualMachineSupervisorTests {
    // Bounded by the suite's time limit: the release runs in a task of its own.
    func until(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func refusesANameAnotherMachineUsesWithTheOtherKind() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await createMachine("web", in: supervisor)
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: "web")

        let taken = ServiceError.networkNameTaken(NetworkSpec(name: "lab", mode: .hostOnly), machines: ["web"])
        await #expect(throws: taken) {
            _ = try await supervisor.change(.network(.shared(name: "lab")), of: "dev")
        }
        #expect(NetworkChoice(try await library.machine(named: "dev").network) == .nat)
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: "dev")
        #expect(NetworkChoice(try await library.machine(named: "dev").network) == .hostOnly(name: "lab"))
    }

    @Test func refusesANameARunningSpecFileNetworkHolds() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        let running = NetworkSpec(name: "lab", subnet: IPv4Subnet("192.168.209.0/24"))
        networks.run(running)

        await #expect(throws: ServiceError.networkNameTaken(running, machines: [])) {
            _ = try await supervisor.change(.network(.shared(name: "lab")), of: "dev")
        }
    }

    @Test func acceptsTheMachinesOwnNetworkInAnotherKind() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: "dev")

        _ = try await supervisor.change(.network(.shared(name: "lab")), of: "dev")

        #expect(NetworkChoice(try await library.machine(named: "dev").network) == .shared(name: "lab"))
    }

    @Test func releasesTheLeaseWhenTheMachineStops() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)
        let lease = try #require(try await supervisor.checkIn(spec.id, worker: 4242, control: control).sharedNetwork)
        try await supervisor.report(WorkerReport(.running, worker: 4242), for: spec.id)
        #expect(networks.released.isEmpty)

        try await supervisor.report(WorkerReport(.stopped, worker: 4242), for: spec.id)

        try await until { networks.released == [lease] }
        #expect(try await supervisor.status().runningNetworks.isEmpty)
    }

    @Test(arguments: [VirtualMachineState.failed, .suspended])
    func releasesTheLeaseWhenTheMachineFailsOrSuspends(_ state: VirtualMachineState) async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)
        let lease = try #require(try await supervisor.checkIn(spec.id, worker: 4242, control: control).sharedNetwork)
        try await supervisor.report(WorkerReport(.running, worker: 4242), for: spec.id)

        try await supervisor.report(WorkerReport(state, worker: 4242), for: spec.id)

        try await until { networks.released == [lease] }
        #expect(networks.held.isEmpty)
    }

    @Test func aNewLeaseReleasesTheOldOne() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)
        let first = try #require(try await supervisor.checkIn(spec.id, worker: 4242, control: control).sharedNetwork)

        let second = try #require(try await supervisor.checkIn(spec.id, worker: 4242, control: control).sharedNetwork)

        #expect(first != second)
        #expect(networks.released == [first])
        #expect(networks.held == [second])
    }

    // The machine stopped while osmatesd waited for its network: nobody would release the lease that came after.
    @Test func releasesALeaseThatCameAfterTheMachineEnded() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)
        networks.delay = .milliseconds(200)
        let checkIn = Task { try await supervisor.checkIn(spec.id, worker: 4242, control: control) }
        while try await supervisor.virtualMachines().first(where: { $0.id == spec.id })?.workerProcessIdentifier
            != 4242
        {
            try await Task.sleep(for: .milliseconds(5))
        }

        try await supervisor.report(WorkerReport(.stopped, worker: 4242), for: spec.id)
        let assignment = try await checkIn.value

        #expect(assignment.sharedNetwork == nil)
        #expect(networks.acquired.count == 1 && networks.held.isEmpty && networks.released.count == 1)
    }

    // A check-in waits for its network while its worker exits and the next run checks in.
    func checkInOutlivedByTheNextRun(
        _ spec: VirtualMachineSpec, in supervisor: VirtualMachineSupervisor
    ) async throws -> (late: Task<MachineAssignment, any Error>, next: NetworkLease) {
        _ = try await supervisor.start(spec)
        networks.holdNextAcquire()
        let late = Task { try await supervisor.checkIn(spec.id, worker: 4242, control: control) }
        try await until { networks.heldAcquires == 1 }
        launcher.exit(4242)
        #expect(try await supervisor.virtualMachines().first { $0.id == spec.id }?.state == .failed)
        _ = try await supervisor.start(spec)
        let next = try #require(try await supervisor.checkIn(spec.id, worker: 4243, control: control).sharedNetwork)
        return (late, next)
    }

    @Test func aLeaseForARunThatEndedLeavesTheNextRunAlone() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        let (late, next) = try await checkInOutlivedByTheNextRun(spec, in: supervisor)

        networks.answerHeldAcquires()

        await #expect(throws: ServiceError.unknownMachine(spec.id)) { try await late.value }
        #expect(networks.held == [next])
        #expect(networks.released.count == 1 && !networks.released.contains(next))
        let status = try #require(try await supervisor.virtualMachines().first { $0.id == spec.id })
        #expect(status.state == .starting && status.failure == nil)
        #expect(try await states(of: spec.id, in: supervisor) == ["starting", "failed", "starting"])
    }

    @Test func aNetworkFailureOfARunThatEndedLeavesTheNextRunAlone() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        let (late, next) = try await checkInOutlivedByTheNextRun(spec, in: supervisor)

        networks.fail(with: NetworkSetupError(Self.hung))
        networks.answerHeldAcquires()

        await #expect(throws: ServiceError.self) { try await late.value }
        #expect(networks.held == [next] && networks.released.isEmpty)
        let status = try #require(try await supervisor.virtualMachines().first { $0.id == spec.id })
        #expect(status.state == .starting && status.failure == nil)
        #expect(try await states(of: spec.id, in: supervisor) == ["starting", "failed", "starting"])
    }

    @Test func aRejoinOfAStoppedMachineHoldsNoLease() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()

        let assignment = try await supervisor.rejoin(
            MachineAssignment(spec: spec), state: .stopped, worker: 4242, control: control)

        #expect(assignment.sharedNetwork == nil)
        #expect(networks.held.isEmpty && networks.released.count == 1)
    }

    @Test func listsTheLibrarysNetworksThatDoNotRun() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: "dev")

        let listing = try await supervisor.library(includingSpace: false)

        #expect(
            listing.networks == [KnownNetwork(spec: NetworkSpec(name: "lab", mode: .hostOnly), machines: ["dev"])])
    }

    @Test func aStartThatMeetsATakenNameIsNetworkNameTaken() async throws {
        let supervisor = makeSupervisor()
        let running = NetworkSpec(name: "lab", mode: .hostOnly)
        networks.run(running)
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)

        await #expect(throws: ServiceError.networkNameTaken(running, machines: [])) {
            try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        }
        launcher.exit(4242)
        let status = try #require(try await supervisor.virtualMachines().first { $0.id == spec.id })
        #expect(status.state == .failed)
        #expect(status.failure?.code == "networkNameTaken")
        #expect(status.detail == status.failure?.description)
    }
}
