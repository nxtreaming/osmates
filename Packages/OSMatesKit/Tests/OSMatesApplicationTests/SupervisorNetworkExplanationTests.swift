import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0104: osmatesd adds the change of macOS since a machine last had its network, which a worker cannot know.
@Suite(.timeLimit(.minutes(1))) struct SupervisorNetworkExplanationTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let networks = FakeNetworkProvider()
    let systems = FakeHostSystemHistory(
        current: HostSystem(version: "27.0.1", build: "26A434"), last: HostSystem(version: "27.0", build: "26A428"))
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue

    init() {
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)), systems: systems)
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
    }

    static let change = "macOS changed from 27.0 (26A428) to 27.0.1 (26A434) since a machine last had its network."
    static let problem = HostNetworkProblem(step: .startMachine, cause: .noAnswer(afterMilliseconds: 15_000))

    func machine() async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    @Test func aConnectedGuestNetworkRecordsTheMacOSItRanOn() async throws {
        let machine = try await machine()
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: FakeMachineControl())
        try await supervisor.record(.networkChanged(.noAddress), for: machine.id)
        #expect(systems.lastNetworked()?.build == "26A428")

        try await supervisor.record(.networkChanged(.connected), for: machine.id)

        #expect(systems.lastNetworked() == systems.current())
    }

    @Test func aWorkersNetworkFailureNamesTheChangeTheMachineAndItsAction() async throws {
        let machine = try await machine()
        let job = try await jobs.startJob(.startMachine(name: "dev", readiness: .running, options: StartOptions()))
        _ = try await waitForLaunch()
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: FakeMachineControl())

        try await supervisor.report(
            WorkerReport(.failed, detail: "x", startFailure: .network(Self.problem), worker: 9), for: machine.id)

        let status = try #require(try await supervisor.virtualMachines().first { $0.id == machine.id })
        let failure = try #require(status.failure)
        #expect(failure.code == "networkUnavailable")
        #expect(failure.problem.description.contains(Self.change))
        #expect(failure.actions == [.start(machine: "dev", withoutNetwork: true, queue: false)])
        #expect(status.detail == failure.description)
        let ended = try await jobs.job(job.id, waiting: .seconds(10))
        #expect(ended.state == .failed && ended.failure?.explanation == failure)
    }

    @Test func noChangeAndNoRecordSayNothingOfMacOS() async throws {
        let machine = try await machine()
        systems.recordNetworked(systems.current())
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: FakeMachineControl())

        try await supervisor.report(
            WorkerReport(.failed, startFailure: .network(Self.problem), worker: 9), for: machine.id)

        let failure = try #require(try await supervisor.virtualMachines().first { $0.id == machine.id }?.failure)
        #expect(!failure.problem.description.contains("macOS changed"))
        let unrecorded = HostSystemChange.between(nil, systems.current())
        #expect(unrecorded == nil)
    }

    @Test func osmatesdsOwnLeaseFailureNamesTheChangeToo() async throws {
        let spec = Fixtures.sharedNetworkSpec()
        networks.fail(with: NetworkSetupError(Self.problem))
        _ = try await supervisor.start(spec)

        do {
            _ = try await supervisor.checkIn(spec.id, worker: 9, control: FakeMachineControl())
            Issue.record("the check-in succeeded")
        } catch ServiceError.networkUnavailable(let machine, let problem) {
            #expect(machine == nil, "a machine from a spec file starts without a network by its spec")
            #expect(problem.description.contains(Self.change))
        }
    }

    func waitForLaunch() async throws -> VirtualMachineID {
        for _ in 0..<200 where launcher.launched.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try #require(launcher.launched.last)
    }
}
