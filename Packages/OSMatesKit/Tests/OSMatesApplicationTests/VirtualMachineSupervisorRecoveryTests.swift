import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0237: a shut-down macOS machine starts once in macOS Recovery, which its configuration never keeps; every other
// machine is refused before anything is saved or launched, and nothing waits for an agent that doesn't run there.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorRecoveryTests {
    let world = UpdateWorld(
        timing: VirtualMachineSupervisor.Timing(
            rejoinGrace: .milliseconds(50), quickAnswer: .seconds(2), agentHintDelay: .zero))
    let recovery = StartOptions(inRecovery: true)

    @discardableResult
    func machine(
        _ name: String, _ system: GuestOperatingSystem = .macOS,
        _ change: (inout MachineConfiguration) -> Void = { _ in }
    ) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"),
            lastBuild: FakeInstalledApp.a)
        change(&machine)
        try await world.store.update(machine)
        return machine
    }

    func refusal(_ name: String, _ options: StartOptions? = nil) async -> ServiceError? {
        do {
            _ = try await world.supervisor.startMachine(named: name, options: options ?? recovery)
            return nil
        } catch {
            return error as? ServiceError
        }
    }

    @Test func startsOnceInRecoveryAndTheNextStartBootsMacOS() async throws {
        let mac = try await machine("mac") { $0.agentAnsweredInLastRun = true }

        _ = try await world.supervisor.startMachine(named: "mac", options: recovery)
        let inRecovery = try await world.supervisor.checkIn(mac.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: mac.id)

        #expect(inRecovery.spec.startsInRecovery)
        try inRecovery.spec.validate()
        #expect(try await world.supervisor.info(of: "mac").startedInRecovery == true)
        let configuration = try await world.library.machine(named: "mac")
        #expect(configuration.agentAnsweredInLastRun == true, "a run in Recovery is no run of the agent's")

        try await world.supervisor.report(.stopped, detail: nil, for: mac.id)
        _ = try await world.supervisor.startMachine(named: "mac", options: StartOptions())
        let next = try await world.supervisor.checkIn(mac.id, worker: 8, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: mac.id)

        #expect(!next.spec.startsInRecovery)
        #expect(try await world.supervisor.info(of: "mac").startedInRecovery == nil)
    }

    // A restart is a cold boot with the run's window and network only (ADR-0131).
    @Test func aRestartBootsMacOS() async throws {
        let mac = try await machine("mac")
        let control = try await world.run(mac, worker: 7, options: recovery)
        world.shutsDown(mac, through: control)

        let restart = Task { try await world.supervisor.restartMachine(named: "mac") }
        try await eventually(timeout: .seconds(20)) {
            try await world.supervisor.info(of: "mac").status.state == .stopped
        }
        world.launcher.exit(7)
        _ = try await restart.value
        let restarted = try await world.supervisor.checkIn(mac.id, worker: 8, control: FakeMachineControl())

        #expect(!restarted.spec.startsInRecovery)
    }

    @Test func refusesEveryOtherMachineBeforeAnythingIsLaunched() async throws {
        try await machine("ubuntu", .linux)
        try await machine("win", .windows)
        let suspended = try await machine("suspended")
        await world.store.suspend(suspended.id, UpdateWorld.suspension)
        let running = try await machine("running")
        _ = try await world.run(running)
        let launched = world.launcher.launched.count

        #expect(await refusal("ubuntu") == .recoveryRefused(machine: "ubuntu", .notMacOS(system: .linux)))
        #expect(await refusal("win") == .recoveryRefused(machine: "win", .notMacOS(system: .windows)))
        #expect(await refusal("running") == .recoveryRefused(machine: "running", .running))
        #expect(await refusal("suspended") == .recoveryRefused(machine: "suspended", .suspended))
        #expect(world.launcher.launched.count == launched)
        #expect(try await world.store.suspension(of: suspended.id) != nil, "no saved memory goes by itself")
    }

    @Test func theRefusalsSayTheNextStep() {
        let linux = ServiceError.recoveryRefused(machine: "ubuntu", .notMacOS(system: .linux)).explanation
        #expect(linux.problem.description == "ubuntu runs Linux, and only a macOS machine starts in macOS Recovery.")
        #expect(linux.kind == .wrongInput && linux.actions.isEmpty)

        let running = ServiceError.recoveryRefused(machine: "mac", .running).explanation
        #expect(running.actions == [.shutDown(machine: "mac")])

        let suspended = ServiceError.recoveryRefused(machine: "mac", .suspended).explanation
        #expect(suspended.actions == [.startFromDisk(machine: "mac", inRecovery: true)])
        #expect(suspended.actions.allSatisfy { $0.isDestructive })
    }

    // The CLI and MCP wait through a job; macOS Recovery has no agent to wait for.
    @Test func aJobThatWaitsForTheAgentIsRefused() async throws {
        try await machine("mac")

        await #expect(throws: ServiceError.recoveryRefused(machine: "mac", .waitsForAgent)) {
            _ = try await world.jobs.startJob(
                .startMachine(name: "mac", readiness: .agent, options: recovery), media: nil)
        }
        #expect(world.launcher.launched.isEmpty)
    }

    // An imported macOS machine's agent that never answered is no hint while it runs in Recovery (ADR-0147).
    @Test func noAgentHintInRecovery() async throws {
        let mac = try await machine("mac") { $0.imported = ImportRecord(.macOSSample(), identity: .kept) }
        let control = FakeMachineControl()
        control.reportedAgentStatus = GuestAgentStatus(problem: "The guest agent has not answered.")
        _ = try await world.run(mac, control: control, options: recovery)

        #expect(try await !world.supervisor.info(of: "mac").agentNeverAnswered)
        let unavailable = ServiceError.guestAgentUnavailable("Nothing answered.")
        #expect(await world.supervisor.agentWaitEnded(mac.id, unavailable) == unavailable)
    }
}
