import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// osmatesd pauses the lease on the worker's pause error as on its report, and keeps a run's clone the person took
// (ADR-0085).
extension VirtualMachineSupervisorLeaseTests {
    static let click = InputAction.click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [])

    func pausedEvents() async throws -> Int {
        try await supervisor.events(after: nil, of: "dev", waiting: .zero).filter {
            if case .controlPaused = $0.kind { true } else { false }
        }.count
    }

    @Test(arguments: [false, true]) func theNextChangeIsRefusedWhicheverArrivesFirst(reportFirst: Bool) async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()
        _ = try await supervisor.takeControl(of: machine.id, for: holder)
        let since = Date.now
        world.control.refuseInput(
            with: .controlPausedByPerson(machine: "dev", since: since, interruptedInput: true))

        if reportFirst {
            try await supervisor.record(.personTookControl, for: machine.id)
        }
        await #expect(throws: ServiceError.controlPausedByPerson(machine: "dev", since: since, interruptedInput: true))
        {
            try await supervisor.perform([Self.click], on: machine.id, by: .client(UUID()), origin: .agent, frame: nil)
        }
        if !reportFirst {
            try await supervisor.record(.personTookControl, for: machine.id)
        }

        #expect(try await supervisor.info(of: "dev").control?.isPaused == true)
        #expect(try await pausedEvents() == 1)
        await #expect(throws: ServiceError.self) { try await supervisor.takeControl(of: machine.id, for: holder) }
    }

    // The person's own input that the worker refuses never pauses a lease.
    @Test func aPersonsRefusedInputPausesNothing() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        _ = try await supervisor.takeControl(of: machine.id, for: holder())
        world.control.refuseInput(
            with: .controlPausedByPerson(machine: "dev", since: .now, interruptedInput: true))

        await #expect(throws: ServiceError.self) {
            try await supervisor.perform([Self.click], on: machine.id, by: .window, origin: .person, frame: nil)
        }

        #expect(try await supervisor.info(of: "dev").control?.isPaused == false)
    }

    func runClone() async throws -> (MachineConfiguration, LeaseHolder) {
        _ = try await world.machine()
        let clone = try await supervisor.clone(
            CloneRequest(source: "dev", name: "dev-run", isEphemeral: true))
        try await world.run(clone, worker: 8)
        let holder = holder()
        _ = try await supervisor.takeControl(of: clone.id, for: holder, takingSnapshot: false)
        return (clone, holder)
    }

    // It returns once the clone has gone.
    @Test func aRunsCloneGoesAtOnceWhileTheAgentHasIt() async throws {
        let (clone, _) = try await runClone()
        try await supervisor.stopsWhenAsked(clone.id, by: world.control, launcher: world.launcher)

        try await supervisor.discardRunClone(clone.id, workspace: .taken)

        #expect(world.control.powerOffCount == 1 && world.control.stopCount == 0)
        #expect(await world.store.configurations[clone.id] == nil)
    }

    @Test func aRunsCloneStaysWhileThePersonHasItAndGoesWhenTheyResume() async throws {
        let (clone, _) = try await runClone()
        try await supervisor.record(.personTookControl, for: clone.id)

        try await supervisor.discardRunClone(clone.id, workspace: .taken)

        #expect(world.control.powerOffCount == 0)
        #expect(world.control.shownControls.last??.discardsOnReturn == true)
        _ = try await supervisor.control(.resume, of: "dev-run")
        #expect(world.control.powerOffCount == 1)
    }

    @Test func aKeptCloneGoesWhenThePersonClosesItsWindow() async throws {
        let (clone, _) = try await runClone()
        try await supervisor.record(.personTookControl, for: clone.id)
        try await supervisor.discardRunClone(clone.id, workspace: .taken)

        try await supervisor.record(.keptCloneUnseen, for: clone.id)

        #expect(world.control.powerOffCount == 1)
    }

    // Its worker says so once nobody sees it, also after the session ended.
    @Test func aKeptCloneOutlivesItsSessionUntilItsWorkerSaysNobodySeesIt() async throws {
        let (clone, _) = try await runClone()
        try await supervisor.record(.personTookControl, for: clone.id)
        try await supervisor.discardRunClone(clone.id, workspace: .taken)
        _ = try await supervisor.control(.end, of: "dev-run")
        #expect(world.control.powerOffCount == 0)

        try await supervisor.record(.keptCloneUnseen, for: clone.id)

        #expect(world.control.powerOffCount == 1)
    }

    // A restarted osmatesd learns from the worker that it kept the clone, and resuming the agent still deletes it.
    @Test func aRejoiningWorkerSaysItsCloneIsKept() async throws {
        _ = try await world.machine()
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "dev-run", isEphemeral: true))
        var lease = MachineLease(machine: clone.id, holder: holder(), acquiredAt: .now)
        lease.pausedSince = .now
        let spec = try await world.library.startSpec(for: clone)

        let assignment = try await supervisor.rejoin(
            MachineAssignment(spec: spec, control: lease, keptForThePerson: true), state: .running, worker: 8,
            control: world.control)
        _ = try await supervisor.control(.resume, of: "dev-run")

        #expect(assignment.keptForThePerson)
        #expect(world.control.powerOffCount == 1)
    }

    // Closing the window of any other machine only hides it.
    @Test func closingTheWindowOfAMachineNotKeptStopsNothing() async throws {
        let (clone, _) = try await runClone()

        try await supervisor.record(.keptCloneUnseen, for: clone.id)

        #expect(world.control.stopCount == 0 && world.control.powerOffCount == 0)
    }
}

// Whenever a kept clone goes, the workspace rule of its run applies: a diff the run did not take is taken by the stop,
// and the workspace of a run that took it or was cancelled goes at once (ADR-0082, ADR-0085).
extension VirtualMachineSupervisorWorkspaceTests {
    // The person takes control in the machine's window.
    func heldSandbox() async throws -> MachineConfiguration {
        let machine = try await sandbox(display: DisplaySpec(width: 1024, height: 768))
        processes.run(500)
        let holder = LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 500, startedAt: FakeProcessMonitor.defaultStart)),
            clientKey: "claude", name: "claude", displayName: "“claude”")
        _ = try await supervisor.takeControl(of: machine.id, for: holder, takingSnapshot: false)
        try await supervisor.record(.personTookControl, for: machine.id)
        return machine
    }

    @Test func aKeptCloneTakesTheDiffItsRunLeftWhenThePersonResumes() async throws {
        let machine = try await heldSandbox()
        try await supervisor.discardRunClone(machine.id, workspace: .take)
        #expect(control.stopCount == 0 && diffs() == 0)

        _ = try await supervisor.control(.resume, of: "sbx")

        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        #expect(diffs() == 1, "the diff came first, then the worker's stop")
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
    }

    // The worker shows the agent driving again while the stop takes the diff, so the agent's input pauses nothing.
    @Test func aResumedKeptCloneLetsTheAgentDriveWhileItsStopTakesTheDiff() async throws {
        let machine = try await heldSandbox()
        try await supervisor.discardRunClone(machine.id, workspace: .take)
        let before = control.guest.spawns
        control.guest.endless = [Self.agent]

        _ = try await supervisor.control(.resume, of: "sbx")

        try await eventually(timeout: .seconds(20)) { control.guest.spawns > before }
        let shown = try #require(control.shownControls.last ?? nil)
        #expect(!shown.isPaused && !shown.discardsOnReturn)
        // The worker refuses an agent's input while the control it was shown is paused.
        control.refuseInput(
            with: shown.lease.pausedSince.map {
                .controlPausedByPerson(machine: "sbx", since: $0, interruptedInput: false)
            })
        let click = VirtualMachineSupervisorLeaseTests.click
        try await supervisor.perform([click], on: machine.id, by: .client(UUID()), origin: .agent, frame: nil)
        #expect(try await supervisor.info(of: "sbx").control?.isPaused == false)
        let kinds = try await events(of: machine)
        let resumed = try #require(kinds.lastIndex(of: .controlResumed(holder: "“claude”")))
        #expect(!kinds[resumed...].contains { if case .controlPaused = $0 { true } else { false } })
        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
    }

    @Test(arguments: [WorkspaceAtStop.taken, .discard])
    func aKeptCloneOfARunThatLeftNoDiffLetsItsWorkspaceGo(_ workspace: WorkspaceAtStop) async throws {
        let machine = try await heldSandbox()
        try await supervisor.discardRunClone(machine.id, workspace: workspace)
        #expect(control.stopCount == 0)
        #expect(try await library.machine(named: "sbx").workspace == nil)

        try await supervisor.record(.keptCloneUnseen, for: machine.id)

        try await eventually(timeout: .seconds(20)) { control.powerOffCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
        #expect(diffs() == 0)
    }

    // The person also paused the machine, then closed its window: the stop resumes it for the diff.
    @Test func aKeptCloneThePersonPausedTakesTheDiffWhenItsWindowCloses() async throws {
        let machine = try await heldSandbox()
        try await supervisor.discardRunClone(machine.id, workspace: .take)
        control.pauseHoldsTheGuest = true
        control.onResume = { [supervisor] in try? await supervisor.report(.running, detail: nil, for: machine.id) }
        try await supervisor.pause(machine.id)
        try await supervisor.report(
            .paused, detail: PauseReason.person.description, pauseReason: .person, for: machine.id)

        try await supervisor.record(.keptCloneUnseen, for: machine.id)

        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        #expect(control.pauseCalls == ["pause", "resume"])
        #expect(diffs() == 1, "the diff came after the resume, then the worker's stop")
        #expect(try await supervisor.virtualMachines().first { $0.id == machine.id }?.state == .stopping)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(20)) { await isGone(machine) }
    }

    @Test func aKeptCloneWhoseDiffFailsStaysWithItsWorkspace() async throws {
        let machine = try await heldSandbox()
        try await supervisor.discardRunClone(machine.id, workspace: .take)
        guest.changes.withLock { $0 = GuestCommandResult(exitCode: 1, standardError: Data("broken".utf8)) }

        _ = try await supervisor.control(.resume, of: "sbx")

        try await eventually(timeout: .seconds(20)) { control.stopCount > 0 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(20)) {
            try await library.machine(named: "sbx").workspace?.outstanding != nil
        }
        #expect(try await library.machine(named: "sbx").workspace?.outstanding?.contains("broken") == true)
    }
}

// A suspended machine runs no agent until it resumes: Take Control, Resume Agent and the agent's input say how it
// resumes, before any lease changes, and End Agent Session still ends the lease (ADR-0064).
extension VirtualMachineSupervisorLeaseTests {
    func suspend(_ machine: MachineConfiguration) async throws {
        let suspension = Suspension(savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct)
        await world.store.suspend(machine.id, suspension)
        try await supervisor.report(WorkerReport(.suspended, worker: 7, suspension: suspension), for: machine.id)
    }

    @Test(arguments: [false, true]) func aSuspendedMachineHasNoAgentToTakeOrGiveBack(personHolds: Bool) async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        _ = try await supervisor.takeControl(of: machine.id, for: holder())
        if personHolds {
            _ = try await supervisor.control(.pause, of: "dev")
        }
        try await suspend(machine)
        let refusal = ServiceError.machineSuspended("dev")

        await #expect(throws: refusal) { try await supervisor.control(personHolds ? .resume : .pause, of: "dev") }
        await #expect(throws: refusal) {
            try await supervisor.perform([Self.click], on: machine.id, by: .client(UUID()), origin: .agent, frame: nil)
        }
        #expect(try await supervisor.info(of: "dev").control?.isPaused == personHolds, "the lease stays as it was")
        #expect(try await pausedEvents() == (personHolds ? 1 : 0))

        #expect(try await supervisor.control(.end, of: "dev") == nil)
        #expect(try await supervisor.info(of: "dev").control == nil)
    }

    @Test func anUnreadableSuspensionNamesItsDiscard() async throws {
        let machine = try await world.machine()
        _ = try await supervisor.takeControl(of: machine.id, for: holder())
        await world.store.suspendUnreadably(machine.id, because: "suspension.json has no key bytes")

        let refusal = await #expect(throws: ServiceError.self) { try await supervisor.control(.pause, of: "dev") }
        #expect(refusal.map { if case .suspensionUnreadable("dev", _) = $0 { true } else { false } } == true)
        #expect(refusal?.explanation.actions == [.startFromDisk(machine: "dev")])
    }
}
