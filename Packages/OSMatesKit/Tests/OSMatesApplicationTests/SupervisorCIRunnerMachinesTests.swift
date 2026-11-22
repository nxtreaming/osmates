import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A pool's slot through osmatesd's own throwaway run: the clone is a run clone, its program gets the runner's
// configuration only once its agent answers, and it is stopped and deleted after the program, a failure and a cancel
// (ADR-0033, ADR-0184).
@Suite(.timeLimit(.minutes(1))) struct SupervisorCIRunnerMachinesTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl(guest: FakeGuestAgent { _ in GuestCommandResult(exitCode: 0) })
    let supervisor: VirtualMachineSupervisor
    let machines: SupervisorCIRunnerMachines

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        machines = SupervisorCIRunnerMachines(
            supervisor: supervisor, host: FakeHostFileSystem(), startTimeout: .seconds(5))
    }

    func base() async throws {
        try await store.update(
            MachineConfiguration(
                name: "base", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "ci")))
    }

    static let runner = GuestProcessRequest(["/home/ci/actions-runner/run.sh"], user: "ci")

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func clone(_ name: String) async throws -> MachineConfiguration? {
        await store.configurations.values.first { $0.name == name }
    }

    // The clone's worker checks in once it is launched, the clone runs, and the worker answers its stop.
    func runs(_ name: String) async throws -> VirtualMachineID {
        var found: VirtualMachineID?
        try await eventually {
            found = try await clone(name).map(\.id).flatMap { launcher.launched.contains($0) ? $0 : nil }
            return found != nil
        }
        let id = try #require(found)
        _ = try await supervisor.checkIn(id, worker: 21, control: control)
        try await supervisor.stopsWhenAsked(id, by: control, launcher: launcher)
        try await supervisor.report(.running, detail: nil, for: id)
        return id
    }

    // Turned off, then deleted once its worker said so and ended.
    func isDeleted(_ id: VirtualMachineID) async throws {
        try await eventually { control.powerOffCount > 0 }
        try await eventually { await store.configurations[id] == nil }
    }

    @Test func readsTheSourcesSystemAndAccount() async throws {
        try await base()

        #expect(try await machines.source(named: "base") == CIRunnerSource(system: .linux, user: "ci"))
        await #expect(throws: ServiceError.self) { try await machines.source(named: "gone") }
    }

    @Test func aRunsCloneGoesAfterItsProgram() async throws {
        try await base()
        let asked = Locked(0)

        let running = Task {
            try await machines.run(Self.runner, from: "base", as: "linux-ci-0a1b2c3d") {
                asked.withLock { $0 += 1 }
                return [CIRunnerPool.configurationVariable: "jit"]
            }
        }
        // Read while it waits for its start: the run ends with it deleted.
        var made: MachineConfiguration?
        try await eventually {
            made = try await clone("linux-ci-0a1b2c3d")
            return made != nil
        }
        let id = try await runs("linux-ci-0a1b2c3d")
        let exit = try await running.value

        #expect(exit.exitCode == 0)
        #expect(asked.value == 1)
        let command = try #require(control.guest.commands.first { $0.arguments == Self.runner.arguments })
        #expect(command.environment[CIRunnerPool.configurationVariable] == "jit")
        #expect(command.user == "ci")
        #expect(made?.ownedByRun == true, "the next osmatesd deletes it if this one ends first")
        #expect(made?.isEphemeral == true)
        try await isDeleted(id)
    }

    // GitHub refused the runner: no program starts, and the clone goes.
    @Test func aFailureBeforeTheProgramDeletesTheClone() async throws {
        try await base()

        let running = Task {
            try await machines.run(Self.runner, from: "base", as: "linux-ci-0a1b2c3d") {
                throw GitHubRunnerError.refused(status: 403, message: "Resource not accessible")
            }
        }
        let id = try await runs("linux-ci-0a1b2c3d")

        await #expect(throws: GitHubRunnerError.self) { try await running.value }
        #expect(!control.guest.commands.contains { $0.arguments == Self.runner.arguments })
        try await isDeleted(id)
    }

    // Removing the pool cancels its slot while GitHub's runner runs: the program is killed and the clone goes. The
    // cancel's kill and the run's own stop are two tasks; a clone marked stopping takes no more guest requests, so the
    // stop is held at its read of the library, which comes before that mark, until the kill has reached the guest.
    @Test func aCancelKillsTheRunnerAndDeletesTheClone() async throws {
        try await base()
        control.guest.endless = [Self.runner.arguments[0]]

        let running = Task {
            try await machines.run(Self.runner, from: "base", as: "linux-ci-0a1b2c3d") { [:] }
        }
        let id = try await runs("linux-ci-0a1b2c3d")
        var runner: String?
        try await eventually {
            runner = control.guest.startedProcesses.first {
                control.guest.request(of: $0)?.arguments == Self.runner.arguments
            }
            return runner != nil
        }
        let process = try #require(runner)
        await store.holdListings()
        running.cancel()

        try await eventually { control.guest.signals(of: process).contains(.kill) }
        await store.releaseListings()
        await #expect(throws: CancellationError.self) { try await running.value }
        try await isDeleted(id)
    }
}
