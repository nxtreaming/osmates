import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The person's input in the window stops an agent's, which never comes from the window (ADR-0077 point 9).
extension VirtualMachineRunnerTests {
    static let lease = MachineLease(
        machine: VirtualMachineID(),
        holder: LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 100))),
            clientKey: "claude", name: "claude-code", displayName: "“claude-code” by Anthropic PBC"),
        acquiredAt: Date(timeIntervalSince1970: 2_000_000_000))

    func drivenMachine() async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let running = try await runningMachine(spec)
        _ = try await running.0.beginControl(ControlState(Self.lease))
        return running
    }

    @Test(.timeLimit(.minutes(1))) func refusesAnAgentsInputWhileThePersonHasTheMachine() async throws {
        let (runner, machine, run, _) = try await drivenMachine()
        var paused = Self.lease
        paused.pausedSince = Date(timeIntervalSince1970: 2_000_000_100)
        try await runner.showControl(ControlState(paused))

        await #expect(
            throws: ServiceError.controlPausedByPerson(
                machine: spec.name, since: paused.pausedSince ?? .now, interruptedInput: false)
        ) {
            try await runner.perform([.press(Keystroke(.a))], by: .agent, origin: .agent)
        }
        try await runner.perform([.press(Keystroke(.b))], by: .window, origin: .person)
        #expect(machine.performed == [.press(Keystroke(.b))])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func stopsABatchAtThePersonsInput() async throws {
        let (runner, machine, run, _) = try await drivenMachine()
        machine.holdInput()
        let batch = Task {
            try await runner.perform([.press(Keystroke(.a)), .press(Keystroke(.b))], by: .agent, origin: .agent)
        }
        try await eventually { machine.performed == [.press(Keystroke(.a))] }

        await runner.personUsedWindow()
        machine.releaseInput()

        await #expect(throws: ServiceError.self) { try await batch.value }
        #expect(machine.performed == [.press(Keystroke(.a))])
        machine.finish(with: .stopped)
        await run.value
    }

    // What the agent pressed before the person's input stopped its batch goes up, through the machine's release of
    // what it holds (ADR-0085); what it never sent was never down.
    @Test(.timeLimit(.minutes(1))) func letsGoOfWhatTheAgentHeldWhenThePersonTakesOver() async throws {
        let (runner, machine, run, _) = try await drivenMachine()
        machine.holdInput()
        let batch = Task {
            try await runner.perform(
                [.keyDown(.shift), .press(Keystroke(.a)), .keyUp(.shift)], by: .agent, origin: .agent)
        }
        try await eventually { machine.performed == [.keyDown(.shift)] }

        await runner.personUsedWindow()
        machine.releaseInput()

        await #expect(throws: ServiceError.self) { try await batch.value }
        #expect(machine.performed == [.keyDown(.shift)])
        #expect(machine.releases == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // An agent's input, which goes one action at a time, is its session's: the session's end lets go of it (ADR-0074).
    @Test(.timeLimit(.minutes(1))) func anAgentsSessionEndLetsGoOfWhatItHeld() async throws {
        let (runner, machine, run, _) = try await drivenMachine()
        try await runner.perform([.keyDown(.shift), .keyDown(.a)], by: .agent, origin: .agent)
        try await runner.perform([.keyDown(.control)], by: .window, origin: .person)

        await runner.callerEnded(.agent)

        #expect(machine.performed.suffix(2) == [.keyUp(.a), .keyUp(.shift)])
        #expect(!machine.performed.contains(.keyUp(.control)))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func reportsThePersonsInputOncePerPause() async throws {
        let (runner, machine, run, coordinator) = try await drivenMachine()

        await runner.personUsedWindow()
        await runner.personUsedWindow()

        #expect(await runner.control?.isPaused == true)
        try await eventually { coordinator.events.contains(.personTookControl) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(coordinator.events.filter { $0 == .personTookControl }.count == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func answersBeginControlWithRecentInput() async throws {
        let (runner, machine, run, _) = try await runningMachine()

        #expect(try await runner.beginControl(ControlState(Self.lease)) == false)
        try await runner.showControl(nil)
        await runner.personUsedWindow()
        #expect(try await runner.beginControl(ControlState(Self.lease)) == true)
        machine.finish(with: .stopped)
        await run.value
    }

    // The window never sees it drive, so nothing of the person's is let go and no stop runs (ADR-0085).
    @Test(.timeLimit(.minutes(1))) func aLeaseThatBeginsWithinThirtySecondsOfThePersonsInputStartsPaused() async throws
    {
        let (runner, machine, run, coordinator) = try await runningMachine()
        await runner.personUsedWindow()

        #expect(try await runner.beginControl(ControlState(Self.lease)) == true)

        #expect(await runner.control?.isPaused == true)
        var latest: MachineReport?
        for await report in await runner.reports() {
            latest = report
            break
        }
        #expect(latest?.control?.isPaused == true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.releases == 0)
        #expect(!coordinator.events.contains(.personTookControl))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func rejoinsWithItsLease() async throws {
        let (runner, machine, run, coordinator) = try await drivenMachine()

        await runner.rejoin()

        #expect(coordinator.rejoins.last?.control == Self.lease)
        machine.finish(with: .stopped)
        await run.value
    }

    // osmatesd's restart leaves the worker and its display, so a frame from before it holds (ADR-0010, ADR-0108).
    @Test(.timeLimit(.minutes(1))) func aFrameHoldsAcrossARejoin() async throws {
        let (runner, machine, run, _) = try await drivenMachine()
        let frame = try await runner.displayState().frame
        let click = InputAction.click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [])

        await runner.rejoin()
        try await runner.perform([click], by: .agent, origin: .agent, frame: frame)

        #expect(machine.performed == [click])
        machine.finish(with: .stopped)
        await run.value
    }

    // Its window shows the lease, and the clipboard carries nothing to the Mac meanwhile.
    @Test(.timeLimit(.minutes(1))) func theWindowShowsTheLease() async throws {
        let (runner, machine, run, _) = try await drivenMachine()
        var latest: MachineReport?
        for await report in await runner.reports() {
            latest = report
            break
        }
        #expect(latest?.control?.holder == "“claude-code” by Anthropic PBC")
        machine.finish(with: .stopped)
        await run.value
    }
}

// A run's throwaway clone osmatesd kept for the person goes once nobody sees it (ADR-0085).
extension VirtualMachineRunnerTests {
    static var kept: ControlState {
        var lease = lease
        lease.pausedSince = Date(timeIntervalSince1970: 2_000_000_100)
        return ControlState(lease, discardsOnReturn: true)
    }

    @Test(.timeLimit(.minutes(1))) func aKeptCloneWhoseWindowWasClosedGoesOnceItIsKept() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        await runner.windowShown()
        try await runner.showControl(ControlState(Self.kept.lease))

        await runner.personClosedWindow()
        #expect(coordinator.events.isEmpty, "the run goes on")
        try await runner.showControl(Self.kept)

        #expect(coordinator.events == [.keptCloneUnseen])
    }

    @Test(.timeLimit(.minutes(1))) func aKeptCloneWhoseLeaseEndsUnseenGoes() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        try await runner.showControl(Self.kept)
        #expect(coordinator.events.isEmpty, "the person may use it without its window")

        try await runner.showControl(nil)

        #expect(coordinator.events == [.keptCloneUnseen])
    }

    @Test(.timeLimit(.minutes(1))) func aKeptCloneShownStaysPastItsLeaseUntilItsWindowCloses() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        await runner.windowShown()
        try await runner.showControl(Self.kept)
        try await runner.showControl(nil)
        #expect(coordinator.events.isEmpty)

        await runner.personClosedWindow()

        #expect(coordinator.events == [.keptCloneUnseen])
    }

    @Test(.timeLimit(.minutes(1))) func rejoinsWithAKeptClone() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await runner.showControl(Self.kept)
        try await runner.showControl(nil)

        await runner.rejoin()

        #expect(coordinator.rejoins.last?.keptForThePerson == true)
        machine.finish(with: .stopped)
        await run.value
    }
}
