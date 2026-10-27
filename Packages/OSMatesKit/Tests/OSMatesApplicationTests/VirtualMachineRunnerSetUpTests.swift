import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0080: the worker of a macOS creation's set-up boot runs MacOSSetUp on its machine.
extension VirtualMachineRunnerTests {
    static let setUpInstallation = MachineAssignment.Installation(setUpStep: .startingMacOS)
    static let setUpLock = URL(filePath: "/fake/Machines/.mac.creating/worker.lock")

    var setUpSpec: VirtualMachineSpec {
        var spec = spec
        spec.boot = .macOS(
            MacOSBoot(
                hardwareModel: URL(filePath: "/m/hardware-model.bin"),
                auxiliaryStorage: URL(filePath: "/m/auxiliary-storage.bin")))
        spec.display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        spec.guestSystem = .macOS
        spec.provisioning = GuestProvisioning(fullName: "ana", user: "ana", password: "s3cret-pass")
        return spec
    }

    // The package's agent answers once the set-up's installer ran.
    func settingUp(
        _ assignment: MachineAssignment, holdingTheStart: Bool = false, timing setUp: MacOSSetUp.Timing? = nil
    ) -> (VirtualMachineRunner, FakeWorkerCoordinator, FakeMacScreen, Task<Void, Never>) {
        let engine = engine
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(system: .macOS)
            guest.isReachable = false
        }
        engine.holdsStarts = holdingTheStart
        let screen = FakeMacScreen(user: "ana") { engine.machines.first?.performed ?? [] }
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        var setUp = setUp ?? MacOSSetUpTests.timing
        setUp.agentWait = .seconds(5)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            bundleLock: FakeBundleLock(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(2), heartbeatInterval: .milliseconds(20), heartbeatTimeout: .milliseconds(200),
                macOSSetUp: setUp),
            guestAgents: .success(FakeGuestAgent.packages), screenReader: screen)
        let run = Task { await runner.run(assignment) }
        return (runner, coordinator, screen, run)
    }

    @Test func runsTheSetUpForASetUpInstallation() async throws {
        let (runner, coordinator, _, run) = settingUp(
            MachineAssignment(spec: setUpSpec, lock: Self.setUpLock, installation: Self.setUpInstallation))

        await run.value

        let machine = try #require(engine.machines.first)
        #expect(coordinator.steps == [.startingMacOS, .installingGuestAgent, .finishing])
        #expect(machine.setUpGuest.commands.map(\.arguments) == [MacGuestTools.installArguments])
        #expect(machine.setUpGuest.commands.first?.standardInput == Data("s3cret-pass\n".utf8))
        #expect(coordinator.events.contains { if case .agentConnected = $0 { true } else { false } })
        #expect(machine.guest.diskFlushes == 1)
        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 0, "through the agent's power/off")
        #expect(machine.performed.contains(.type(MacGuestTools.setUpCommand)))
        #expect(await runner.installation?.setUpStep == .finishing, "a rejoin carries the set-up's step")
    }

    // The guest's own stop goes from running to stopped, which the supervisor counts after `finishing` (ADR-0072).
    @Test func theSetUpsStopReportsNoStopping() async throws {
        let (_, coordinator, _, run) = settingUp(
            MachineAssignment(spec: setUpSpec, lock: Self.setUpLock, installation: Self.setUpInstallation))

        await run.value

        #expect(coordinator.reports == [.init(state: .running), .init(state: .stopped)])
    }

    // Still the guest's own stop, with no `stopping`.
    @Test func theSetUpPressesThePowerButtonWhenPowerOffFails() async throws {
        let (_, coordinator, _, run) = settingUp(
            MachineAssignment(spec: setUpSpec, lock: Self.setUpLock, installation: Self.setUpInstallation),
            holdingTheStart: true)
        try await eventually { engine.machines.count == 1 }
        let machine = try #require(engine.machines.first)
        machine.guest.powerOffOutcome = .refused("shutdown failed (exit status: 1): it said nothing")
        machine.releaseStart()

        await run.value

        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 1)
        #expect(coordinator.reports == [.init(state: .running), .init(state: .stopped)])
        #expect(coordinator.steps == [.startingMacOS, .installingGuestAgent, .finishing])
    }

    @Test func aFailedSetUpTurnsTheMachineOffAsFailed() async throws {
        let (_, coordinator, _, run) = settingUp(
            MachineAssignment(spec: setUpSpec, lock: Self.setUpLock, installation: Self.setUpInstallation),
            holdingTheStart: true)
        try await eventually { engine.machines.count == 1 }
        let machine = try #require(engine.machines.first)
        machine.installerResult = GuestCommandResult(
            exitCode: 1, standardError: Data("installer: Error - the package is damaged".utf8))
        machine.releaseStart()

        await run.value

        #expect(coordinator.reportedStates == [.running, .failed])
        let detail = try #require(coordinator.reports.last?.detail)
        #expect(
            detail.hasPrefix(
                "The installer exited with 1: installer: Error - the package is damaged; the screen showed:"),
            "\(detail)")
        #expect(!detail.contains("s3cret-pass"))
        #expect(machine.stops == 1 && machine.stopRequests == 0)
        #expect(coordinator.steps == [.startingMacOS, .installingGuestAgent])
    }

    // The person's pause at Terminal, longer than the prompt's wait, takes nothing from the set-up (ADR-0080).
    @Test func theSetUpWaitsOutAPause() async throws {
        var timing = MacOSSetUpTests.timing
        timing.promptWait = .seconds(1)
        let (runner, coordinator, screen, run) = settingUp(
            MachineAssignment(spec: setUpSpec, lock: Self.setUpLock, installation: Self.setUpInstallation),
            holdingTheStart: true,
            timing: timing)
        screen.showsPrompt = false
        try await eventually { engine.machines.count == 1 }
        let machine = try #require(engine.machines.first)
        machine.releaseStart()
        try await eventually { machine.performed.contains(.press(MacOSSetUp.open)) }

        try await runner.pause()
        try await Task.sleep(for: .milliseconds(1500))
        screen.showsPrompt = true
        try await Task.sleep(for: .milliseconds(100))
        #expect(!machine.performed.contains(.type(MacGuestTools.setUpCommand)), "nothing is typed while paused")
        try await runner.resume()
        await run.value

        #expect(coordinator.steps == [.startingMacOS, .installingGuestAgent, .finishing])
        #expect(coordinator.reportedStates == [.running, .paused, .running, .stopped])
        #expect(machine.performed.filter { $0 == .type(MacGuestTools.setUpCommand) }.count == 1)
    }

    @Test func readiesVisionForTheSetUp() async throws {
        let (_, _, screen, run) = settingUp(
            MachineAssignment(spec: setUpSpec, lock: Self.setUpLock, installation: Self.setUpInstallation))

        await run.value

        #expect(screen.preparations == 1)
    }

    // Without a set-up installation, provisioning alone starts no set-up.
    @Test func aLibraryMachineRunsNoSetUp() async throws {
        let (_, coordinator, screen, run) = settingUp(MachineAssignment(spec: setUpSpec))
        try await eventually { coordinator.reportedStates == [.running] }
        try await Task.sleep(for: .milliseconds(100))

        let machine = try #require(engine.machines.first)
        machine.finish(with: .stopped)
        await run.value

        #expect(screen.reads == 0 && screen.preparations == 0)
        #expect(machine.performed.isEmpty && coordinator.steps.isEmpty)
    }
}
