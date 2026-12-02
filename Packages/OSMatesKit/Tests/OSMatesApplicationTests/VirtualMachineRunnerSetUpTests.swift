import Foundation
import OSMatesDomain
import OSMatesExpectations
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
        _ assignment: MachineAssignment, holdingTheStart: Bool = false, timing setUp: MacOSSetUp.Timing? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in },
        prepare: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) -> (VirtualMachineRunner, FakeWorkerCoordinator, FakeMacScreen, Task<Void, Never>) {
        let engine = engine
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(system: .macOS)
            guest.isReachable = false
            prepare(guest)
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
            guestAgents: .success(FakeGuestAgent.packages), log: log, screenReader: screen,
            hostLocale: FakeHostLocale())
        let run = Task { await runner.run(assignment) }
        return (runner, coordinator, screen, run)
    }

    // MARK: - Language, region, time zone and keyboard (ADR-0125)

    var localeSpec: VirtualMachineSpec {
        var spec = setUpSpec
        spec.provisioning?.locale = FakeHostLocale.london
        return spec
    }

    @Test func theSetUpSetsTheLocaleItWasGiven() async throws {
        let (_, coordinator, _, run) = settingUp(
            MachineAssignment(spec: localeSpec, lock: Self.setUpLock, installation: Self.setUpInstallation))

        await run.value

        let machine = try #require(engine.machines.first)
        #expect(machine.guest.localeSettings == [FakeHostLocale.london])
        #expect(coordinator.setUps == [MacOSLocale.NotSet()])
        #expect(coordinator.steps == [.startingMacOS, .installingGuestAgent, .finishing])
        #expect(machine.guest.powerOffs == 1)
        // The set-up's keys went before the step, on provisioning's layout: positions, unmapped.
        #expect(machine.performed.contains(.press(MacOSSetUp.closeWindow)))
    }

    @Test func aSetUpWithoutALocaleSetsNothing() async throws {
        let (_, coordinator, _, run) = settingUp(
            MachineAssignment(spec: setUpSpec, lock: Self.setUpLock, installation: Self.setUpInstallation))

        await run.value

        #expect(try #require(engine.machines.first).guest.localeSettings.isEmpty)
        #expect(coordinator.setUps.isEmpty)
    }

    // Only values the step sent are logged and reported: anything else the guest names is its own text.
    @Test func whatTheGuestLackedIsRecorded() async throws {
        let lacking = MacOSLocale.NotSet(timeZone: "Europe/London", keyboardLayouts: ["com.apple.keylayout.Dvorak"])
        var said = lacking
        said.systemLanguage = HostileGuest.hostile
        said.keyboardLayouts.append("\u{1B}]52;c;b3NtYXRlcw==\u{07}")
        let log = VirtualMachineRunnerDisplayTests.Log()
        let (_, coordinator, _, run) = settingUp(
            MachineAssignment(spec: localeSpec, lock: Self.setUpLock, installation: Self.setUpInstallation),
            log: { line in log.lines.withLock { $0.append(line) } },
            prepare: { [said] guest in guest.answerLocaleSetting(lacking: said) })

        await run.value

        #expect(coordinator.setUps == [lacking])
        #expect(coordinator.reportedStates == [.running, .stopped], "a value the guest lacks fails nothing")
        let lines = log.lines.withLock { $0 }
        #expect(
            lines.contains { $0.contains("The guest lacks time zone Europe/London, layout com.apple.keylayout.Dvorak") }
        )
        #expect(!lines.contains { $0.contains("\u{1B}") || $0.contains(HostileGuest.canary.uppercased()) })
    }

    // A Resume whose agent answers at the start maps cmd+q and cmd+w through the guest's layout, or presses neither.
    func resuming(answering locale: GuestLocaleState?) async throws -> (FakeMachine, [String]) {
        let log = VirtualMachineRunnerDisplayTests.Log()
        let (_, _, _, run) = settingUp(
            MachineAssignment(spec: setUpSpec, lock: Self.setUpLock, installation: Self.setUpInstallation),
            log: { line in log.lines.withLock { $0.append(line) } },
            prepare: { guest in
                guest.isReachable = true
                guest.answerLocale(locale)
            })
        await run.value
        return (try #require(engine.machines.first), log.lines.withLock { $0 })
    }

    @Test func aResumeOnDvorakPressesItsKeys() async throws {
        let (machine, _) = try await resuming(answering: Self.session("com.apple.keylayout.Dvorak"))
        let close = try #require(MacKeyMapSamples.dvorak.shortcutKey(for: .w, command: true))
        #expect(close != .w)
        #expect(machine.performed.contains(.press(Keystroke(close, modifiers: [.command]))))
        #expect(!machine.performed.contains(.press(MacOSSetUp.closeWindow)))
    }

    @Test func aResumeOnALayoutThisMacLacksPressesNothing() async throws {
        let (machine, log) = try await resuming(answering: Self.session("com.example.keylayout.Colemak"))
        #expect(!machine.performed.contains { if case .press = $0 { true } else { false } }, "\(machine.performed)")
        #expect(log.contains { $0.contains("presses neither cmd+q nor cmd+w") }, "\(log)")
        #expect(log.contains { $0.contains("Finder's Utilities window may come back") })
    }

    @Test func aResumeOnABCPressesThePositions() async throws {
        let (machine, _) = try await resuming(answering: Self.session("com.apple.keylayout.ABC"))
        #expect(machine.performed.contains(.press(MacOSSetUp.closeWindow)))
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
