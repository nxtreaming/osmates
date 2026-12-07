import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The guest agent first, the power button when it cannot, and a machine turned off after the grace says so
// (ADR-0049).
extension VirtualMachineRunnerTests {
    static let asking = FakeWorkerCoordinator.Report(
        state: .stopping, detail: "Asking the guest agent to shut the guest down.")
    static let couldNot = "Pressing the power button; the guest agent could not shut the guest down: "
    static let pressing = FakeWorkerCoordinator.Report(state: .stopping, detail: "Pressing the power button.")

    static func turnedOff(after grace: String) -> FakeWorkerCoordinator.Report {
        .init(
            state: .stopped,
            detail: "The guest did not shut down within \(grace), so the machine was turned off as by a power cut.")
    }

    static let turningPausedOff = FakeWorkerCoordinator.Report(
        state: .stopping, detail: "Turning the paused machine off.")
    static let pausedByPerson = FakeWorkerCoordinator.Report(
        state: .paused, detail: PauseReason.person.description, pauseReason: .person)

    static func expectNothingAfterTheFinalReport(
        _ coordinator: FakeWorkerCoordinator, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let reports = coordinator.reports
        #expect(
            reports.firstIndex { $0.state.isFinal } == reports.indices.last, "\(reports)",
            sourceLocation: sourceLocation)
    }

    func machineWithAnAgent(
        heartbeatTimeout: Duration = .milliseconds(200), _ outcome: FakeGuestAgent.PowerOffOutcome = .powersOff,
        clock: any Clock<Duration> = SuspendingClock()
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let (runner, machine, run, coordinator) = try await runningMachine(
            heartbeatTimeout: heartbeatTimeout, clock: clock)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.powerOffOutcome = outcome
        return (runner, machine, run, coordinator)
    }

    // A machine whose start or restore waits until `releaseStart()`.
    func startingMachine(
        _ spec: VirtualMachineSpec? = nil
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let spec = spec ?? self.spec
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        engine.holdsStarts = true
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { await runner.machine != nil }
        let machine = try #require(engine.machines.first)
        return (runner, machine, run, coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func asksTheAgentToPowerTheGuestOff() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 0)
        #expect(coordinator.reports.suffix(2) == [Self.asking, .init(state: .stopped)])
        #expect(!coordinator.reports.contains { $0.detail?.hasPrefix("Pressing") == true })
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func pressesThePowerButtonWhenTheAgentRefuses() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.refused("Access is denied."))

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 1)
        #expect(
            coordinator.reports.suffix(3) == [
                Self.asking, .init(state: .stopping, detail: Self.couldNot + "Access is denied."),
                .init(state: .stopped),
            ])
    }

    @Test(.timeLimit(.minutes(1))) func pressesThePowerButtonWhenTheAgentDoesNotAnswer() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.hangs)

        await runner.shutDown(timeout: .seconds(5))
        await run.value

        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 1)
        #expect(
            coordinator.reports.suffix(3) == [
                Self.asking,
                .init(
                    state: .stopping, detail: Self.couldNot + "The agent did not answer within 200 milliseconds."),
                .init(state: .stopped),
            ])
    }

    // A Linux agent without systemd leaves the shutdown to the power button, which is no failure.
    @Test(.timeLimit(.minutes(1))) func pressesThePowerButtonWhenTheAgentDeclines() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.unavailable)

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 1)
        #expect(
            coordinator.reports.suffix(3) == [
                Self.asking, .init(state: .stopping, detail: "Pressing the power button."), .init(state: .stopped),
            ])
    }

    // The guest is untrusted.
    @Test(.timeLimit(.minutes(1))) func reportsWhatTheAgentSaidPrintableAndShort() async throws {
        let said = "Access is denied.\n\u{1B}[31m" + String(repeating: "x", count: 2048)
        let (runner, _, run, coordinator) = try await machineWithAnAgent(.refused(said))

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        let detail = try #require(coordinator.reports.first { $0.detail?.hasPrefix(Self.couldNot) == true }?.detail)
        let reason = detail.dropFirst(Self.couldNot.count)
        #expect(reason.hasPrefix("Access is denied.  [31mxxx"))
        #expect(reason.utf8.count <= GuestText.maximumLength)
        #expect(!detail.unicodeScalars.contains { $0.properties.generalCategory == .control })
    }

    @Test(.timeLimit(.minutes(1))) func turnsOffAGuestThatSaidYesAndRunsOn() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.ignored)

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 0, "nothing after the agent's yes")
        #expect(await machine.isRunning == false)
        #expect(coordinator.reports.suffix(2) == [Self.asking, Self.turnedOff(after: "1 second")])
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    // The worker exits once the run ends, by when osmatesd has heard why the machine was turned off.
    @Test(.timeLimit(.minutes(1))) func reportsTheForcedStopBeforeTheRunEnds() async throws {
        let (runner, _, run, coordinator) = try await machineWithAnAgent(.ignored)

        let shutDown = Task { await runner.shutDown(timeout: .milliseconds(300)) }
        await run.value

        #expect(coordinator.reports.last == Self.turnedOff(after: "300 milliseconds"))
        let reports = coordinator.reports.count
        await shutDown.value
        #expect(coordinator.reports.count == reports)
    }

    // A guest that stopped on its own as the shutdown came: the worker still exits after the run loop's report.
    @Test(.timeLimit(.minutes(1))) func waitsForTheReportOfAGuestThatHasJustStopped() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()

        coordinator.holdsReports = true
        machine.finish(with: .stopped)
        let shutDown = Task {
            await runner.shutDown(timeout: .seconds(1))
            return ContinuousClock.now
        }
        try await Task.sleep(for: .milliseconds(300))
        let reported = ContinuousClock.now
        coordinator.holdsReports = false

        #expect(await shutDown.value >= reported, "the shutdown waits for the run loop's report")
        #expect(machine.guest.powerOffs == 0 && machine.stopRequests == 0)
        #expect(coordinator.reports.filter(\.state.isFinal) == [.init(state: .stopped)])
        await run.value
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    // The agent's yes is lost as the guest powers off; the run loop's report is the last.
    @Test(.timeLimit(.minutes(1))) func reportsNothingAfterTheGuestHasStopped() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.powersOffUnanswered)

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 0)
        #expect(coordinator.reports.suffix(2) == [Self.asking, .init(state: .stopped)])
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    // An agent being updated, or one the worker refused, serves nothing.
    @Test(.timeLimit(.minutes(1))) func pressesThePowerButtonWhileTheAgentIsUpdated() async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(held: true)
        try await eventually { await runner.agentStatus().update != nil }

        await runner.shutDown(timeout: .seconds(1))
        await run.value
        machine.guest.releaseUpdates()

        #expect(machine.guest.powerOffs == 0 && machine.stopRequests == 1)
        #expect(coordinator.reports.suffix(2) == [Self.pressing, .init(state: .stopped)])
    }

    @Test(.timeLimit(.minutes(1))) func pressesThePowerButtonWhenTheAgentIsRefused() async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(
            outcomes: [.keepsItsBuild(reason: "disk full")])
        try await eventually { await runner.agentStatus().update == .failed(reason: "disk full") }

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.guest.powerOffs == 0 && machine.stopRequests == 1)
        #expect(coordinator.reports.suffix(2) == [Self.pressing, .init(state: .stopped)])
    }

    // A machine that is not running yet, as while it starts or restores, is shut down once it runs, and the guest
    // monitor does not start.
    @Test(.timeLimit(.minutes(1))) func shutsDownAMachineThatRunsAfterTheStopCame() async throws {
        let (runner, machine, run, coordinator) = try await startingMachine()

        let shutDown = Task { await runner.shutDown(timeout: .seconds(2)) }
        try await eventually { await runner.isShuttingDown }
        machine.releaseStart()
        await shutDown.value
        await run.value

        #expect(machine.stopRequests == 1 && machine.guestAgentConnections == 0)
        #expect(coordinator.reports == [Self.pressing, .init(state: .stopped)])
    }

    @Test(.timeLimit(.minutes(1))) func turnsOffAMachineThatDoesNotRunInTime() async throws {
        var spec = spec
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        let (runner, machine, run, coordinator) = try await startingMachine(spec)

        await runner.shutDown(timeout: .milliseconds(300))

        #expect(machine.stopRequests == 0 && machine.guest.powerOffs == 0)
        #expect(
            coordinator.reports == [
                .init(
                    state: .stopped,
                    detail: "The machine was still starting, restoring or taking a snapshot after 300 milliseconds, "
                        + "so it was turned off as by a power cut.")
            ])
        machine.releaseStart()
        await run.value
    }

    // Virtualization.framework's machine runs while it restores, and refuses a stop request until it is done.
    @Test(.timeLimit(.minutes(1))) func asksARestoringMachineOnceItCanBeAsked() async throws {
        var spec = spec
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        let (runner, machine, run, coordinator) = try await startingMachine(spec)
        machine.runWhileHeld()
        machine.guest.isReachable = false

        let shutDown = Task { await runner.shutDown(timeout: .seconds(2)) }
        try await eventually { await runner.isShuttingDown }
        #expect(machine.stopRequests == 0)
        machine.releaseStart()
        await shutDown.value
        await run.value

        #expect(machine.stopRequests == 1)
        #expect(coordinator.reports == [Self.pressing, .init(state: .stopped)])
    }

    // And while it saves a snapshot.
    @Test(.timeLimit(.minutes(1))) func asksAMachineOnceItsSnapshotEnds() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine { $0.isReachable = false }
        machine.runWhileHeld()
        machine.holdSnapshots()
        let snapshot = Task {
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: true).isWhole
        }
        try await eventually { machine.snapshots.count == 1 }

        let shutDown = Task { await runner.shutDown(timeout: .seconds(2)) }
        try await eventually { await runner.agentWaiters.count == 1 }
        #expect(machine.stopRequests == 0)
        machine.releaseSnapshots()
        #expect(try await snapshot.value)
        await shutDown.value
        await run.value

        #expect(machine.stopRequests == 1)
        #expect(coordinator.reports.suffix(2) == [Self.pressing, .init(state: .stopped)])
    }

    @Test(.timeLimit(.minutes(1))) func shutsDownOnce() async throws {
        let (runner, machine, run, _) = try await machineWithAnAgent(.ignored)

        async let first: Void = runner.shutDown(timeout: .milliseconds(300))
        async let second: Void = runner.shutDown(timeout: .milliseconds(300))
        _ = await (first, second)
        await run.value

        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 0)
    }

    @Test(.timeLimit(.minutes(1))) func pressesThePowerButtonOnce() async throws {
        let (runner, machine, run, _) = try await runningMachine { $0.isReachable = false }
        machine.ignoreStopRequests()

        async let first: Void = runner.shutDown(timeout: .milliseconds(300))
        async let second: Void = runner.shutDown(timeout: .milliseconds(300))
        _ = await (first, second)
        await run.value

        #expect(machine.stopRequests == 1)
    }

    @Test(.timeLimit(.minutes(1))) func reportsNothingButTheShutdownOnceItStarts() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.ignored)

        let shutDown = Task { await runner.shutDown(timeout: .milliseconds(500)) }
        try await eventually { machine.guest.powerOffs == 1 }
        machine.emit(.networkLost("bridge removed"))
        await shutDown.value
        await run.value

        let afterStop = coordinator.reports.drop { $0.state != .stopping }
        #expect(!afterStop.contains { $0.state == .running }, "\(coordinator.reports)")
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    // osmatesd's stop of a machine the person paused asks the guest as a running one's, instead of cutting its power
    // (ADR-0048).
    @Test(.timeLimit(.minutes(1))) func aStopThroughOsmatesdResumesThePersonsPauseFirst() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        try await runner.pause()

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.pauses == ["pause", "resume"])
        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 0)
        #expect(coordinator.reports.suffix(3) == [Self.pausedByPerson, Self.asking, .init(state: .stopped)])
    }

    // The pause holds the lifecycle turn, which the shutdown waits for; a pause after the shutdown started is refused.
    @Test(.timeLimit(.minutes(1))) func liftsAPauseInFlightWhenTheShutdownStarts() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        machine.holdPauses()
        let pause = Task { try await runner.pause() }
        try await eventually { machine.pauses == ["pause"] }

        let shutDown = Task { await runner.shutDown(timeout: .seconds(2)) }
        try await eventually { await runner.lifecycleTurns.waiting == 1 }
        machine.releasePauses()
        try await pause.value
        await shutDown.value
        await run.value

        #expect(machine.pauses == ["pause", "resume"])
        #expect(machine.guest.powerOffs == 1 && machine.stopRequests == 0)
        #expect(coordinator.reports.suffix(2) == [Self.asking, .init(state: .stopped)])
        #expect(!coordinator.reports.contains(Self.turningPausedOff))
    }

    // So only the host's hold turns the machine off at once.
    @Test(.timeLimit(.minutes(1))) func refusesThePersonsPauseDuringTheShutdown() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.ignored)
        let shutDown = Task { await runner.shutDown(timeout: .milliseconds(500)) }
        try await eventually { machine.guest.powerOffs == 1 }

        await #expect(throws: ServiceError.workerNotReady(spec.id)) { try await runner.pause() }
        await #expect(throws: ServiceError.workerNotReady(spec.id)) { try await runner.resume() }
        await shutDown.value
        await run.value

        #expect(machine.pauses.isEmpty)
        #expect(coordinator.reports.last == Self.turnedOff(after: "500 milliseconds"))
    }

    // A snapshot that holds the lifecycle turn past the grace is what held the machine, which stays paused. The
    // runner's clock moves only as the test moves it: by the snapshot's wait, after which nothing waits.
    @Test(.timeLimit(.minutes(1))) func turnsOffAPausedMachineWhoseSnapshotOutlastsTheGrace() async throws {
        let clock = ManualClock()
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(clock: clock)
        try await runner.pause()
        machine.holdSnapshots()
        let snapshot = Task {
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: true).isWhole
        }
        try await eventually { machine.snapshots.count == 1 }

        let started = clock.now
        let shutDown = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await eventually { await runner.agentWaiters.count == 1 }
        clock.advance(by: .seconds(1))
        try await value(of: shutDown)

        #expect(started.duration(to: clock.now) < .seconds(3))
        #expect(
            coordinator.reports.suffix(2) == [
                Self.pausedByPerson,
                .init(
                    state: .stopped,
                    detail: "The machine was still starting, restoring or taking a snapshot after 1 second, so it "
                        + "was turned off as by a power cut."),
            ])
        machine.releaseSnapshots()
        _ = try? await snapshot.value
        await run.value
        try await eventually { await !runner.lifecycleTurns.isHeld }
        #expect(machine.pauses == ["pause"], "the turn, late, lifts nothing")
        #expect(machine.guest.powerOffs == 0 && machine.stopRequests == 0)
    }

    @Test(.timeLimit(.minutes(1))) func turnsOffAPersonsPauseThatCannotBeLifted() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        try await runner.pause()
        machine.refuseResumes()

        await runner.shutDown(timeout: .seconds(5))
        await run.value

        #expect(machine.pauses == ["pause"])
        #expect(machine.guest.powerOffs == 0 && machine.stopRequests == 0)
        #expect(
            coordinator.reports.suffix(2) == [
                Self.turningPausedOff,
                .init(
                    state: .stopped,
                    detail: "The machine was paused, so it was turned off as by a power cut: the person paused it."),
            ])
    }

    // Force Stop stays enabled while the machine stops.
    @Test(.timeLimit(.minutes(1))) func forceStopEndsTheShutdown() async throws {
        let clock = ManualClock()
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.ignored, clock: clock)
        let started = clock.now
        let shutDown = Task { await runner.shutDown(timeout: .seconds(30)) }
        try await eventually { machine.guest.powerOffs == 1 }

        await runner.forceStop()
        await shutDown.value
        await run.value

        #expect(started.duration(to: clock.now) < .seconds(5))
        #expect(machine.stopRequests == 0)
        #expect(coordinator.reports.last == .init(state: .stopped))
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    // The guest the window asked has not shut down: osmatesd's stop asks it through the agent.
    @Test(.timeLimit(.minutes(1))) func aStopThroughOsmatesdAfterTheWindowsShutDown() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        machine.ignoreStopRequests()
        try await runner.requestShutDown()

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.stopRequests == 1 && machine.guest.powerOffs == 1)
        #expect(
            coordinator.reports.suffix(3) == [
                .init(state: .running, detail: VirtualMachineRunner.shutDownRequested), Self.asking,
                .init(state: .stopped),
            ])
    }

    // The host's hold outranks the person's pause, which the stop then does not lift.
    @Test(.timeLimit(.minutes(1))) func turnsOffAMachineTheHostHoldsThoughThePersonPausedIt() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        machine.ignoreStopRequests()
        try await runner.pause()
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reports.last == Self.paused }

        await runner.shutDown()
        await run.value

        #expect(machine.pauses == ["pause"])
        #expect(machine.guest.powerOffs == 0 && machine.stopRequests == 0)
        #expect(
            coordinator.reports.suffix(2) == [
                Self.turningPausedOff, .init(state: .stopped, detail: Self.turnedOffWhilePaused),
            ])
    }

    // The agent goes away as the guest shuts down, which is no reason to call it lost.
    @Test(.timeLimit(.minutes(1))) func stopsWatchingTheGuestOnceItShutsDown() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.ignored)

        let shutDown = Task { await runner.shutDown(timeout: .milliseconds(500)) }
        try await eventually { machine.guest.powerOffs == 1 }
        machine.refuseGuestAgentConnections(.max)
        machine.guest.disconnect()
        await shutDown.value
        await run.value

        #expect(!coordinator.events.contains(.agentLost) && !coordinator.events.contains(.guestUnresponsive))
    }

    // A stop during a snapshot waits for it and then gives the guest its whole grace: the engine's guest cannot answer
    // the agent or the power button while the hold copies its disk (ADR-0053).
    @Test(.timeLimit(.minutes(1))) func givesTheGuestTheWholeGraceAfterASnapshot() async throws {
        let clock = ManualClock()
        let (runner, machine, run, coordinator) = try await runningMachine(snapshotWait: .seconds(10), clock: clock)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.holdSnapshots()
        let snapshot = Task {
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: false).isWhole
        }
        try await eventually { machine.snapshots.count == 1 }

        let shutDown = Task { await runner.shutDown(timeout: .seconds(1)) }
        try await eventually { await runner.agentWaiters.count == 1 }
        clock.advance(by: .milliseconds(1500))
        #expect(machine.guest.powerOffs == 0 && machine.stopRequests == 0, "nobody to ask while the hold lasts")
        machine.releaseSnapshots()
        _ = try await snapshot.value
        await shutDown.value
        await run.value

        #expect(machine.guest.powerOffs == 1)
        #expect(coordinator.reports.suffix(2) == [Self.asking, .init(state: .stopped)])
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func turnsOffAMachineWhoseSnapshotHoldsPastTwoMinutes() async throws {
        let clock = ManualClock()
        let (runner, machine, run, coordinator) = try await runningMachine(
            snapshotWait: VirtualMachineRunner.snapshotWait, clock: clock)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.holdSnapshots()
        let snapshot = Task {
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: false).isWhole
        }
        try await eventually { machine.snapshots.count == 1 }

        let started = clock.now
        let shutDown = Task { await runner.shutDown(timeout: .seconds(30)) }
        try await eventually { await runner.agentWaiters.count == 1 }
        clock.advance(by: VirtualMachineRunner.snapshotWait)
        try await value(of: shutDown)

        #expect(
            started.duration(to: clock.now) < VirtualMachineRunner.snapshotWait + .seconds(5),
            "the grace does not start while the snapshot holds")
        #expect(machine.guest.powerOffs == 0 && machine.stopRequests == 0)
        #expect(
            coordinator.reports.last
                == .init(
                    state: .stopped,
                    detail: "The machine was still starting, restoring or taking a snapshot after 2 minutes, so it "
                        + "was turned off as by a power cut."))
        machine.releaseSnapshots()
        _ = try? await snapshot.value
        await run.value
        Self.expectNothingAfterTheFinalReport(coordinator)
    }
}
