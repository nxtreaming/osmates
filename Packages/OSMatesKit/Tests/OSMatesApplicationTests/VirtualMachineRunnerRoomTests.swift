import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A Virtualization.framework machine paused before its volume filled: its guest shuts down on the room it kept, and
// it is cut only when that runs out (ADR-0073).
extension VirtualMachineRunnerTests {
    static let volumeLow = PauseReason.volumeLow(path: "/Volumes/Low/disk.img", resumesAt: 6 << 30)
    static let pausedForRoom = FakeWorkerCoordinator.Report(
        state: .paused, detail: volumeLow.description, pauseReason: volumeLow)
    static let cutForRoom = FakeWorkerCoordinator.Report(
        state: .stopped,
        detail:
            "The machine was paused, so it was turned off as by a power cut: the volume holding /Volumes/Low/disk.img "
            + "is nearly full.")

    func machinePausedForRoom(
        _ outcome: FakeGuestAgent.PowerOffOutcome = .unavailable
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(outcome)
        machine.emit(.paused(Self.volumeLow))
        try await eventually { coordinator.reports.last == Self.pausedForRoom }
        return (runner, machine, run, coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func shutsDownAMachinePausedForRoom() async throws {
        let (runner, machine, run, coordinator) = try await machinePausedForRoom()

        await runner.shutDown(timeout: .seconds(5))
        await run.value

        #expect(machine.shutdownLifts.count == 1)
        #expect(machine.shutdownLifts.allSatisfy { $0 > .seconds(4) && $0 <= .seconds(5) }, "the guest's grace")
        #expect(machine.stopRequests == 1)
        #expect(coordinator.reports.suffix(2) == [Self.pressing, .init(state: .stopped)], "not cut")
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func cutsAMachineWhoseRoomRunsOutDuringItsShutdown() async throws {
        let (runner, machine, run, coordinator) = try await machinePausedForRoom()
        machine.ignoreStopRequests()

        let shutDown = Task { await runner.shutDown(timeout: .seconds(20)) }
        try await eventually { machine.stopRequests == 1 }
        machine.emit(.paused(Self.volumeLow))
        await shutDown.value
        await run.value

        #expect(machine.stops == 1)
        #expect(coordinator.reports.last == Self.cutForRoom)
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    // The guest's own shutdown writes, or the Mac's other work, can take the volume to the reserve after the stop began.
    @Test(.timeLimit(.minutes(1))) func shutsDownAMachinePausedForRoomDuringItsShutdown() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.unavailable)
        machine.ignoreStopRequests()

        let shutDown = Task { await runner.shutDown(timeout: .seconds(20)) }
        try await eventually { machine.stopRequests == 1 }
        machine.emit(.paused(Self.volumeLow))
        try await eventually { machine.shutdownLifts.count == 1 }
        machine.finish(with: .stopped)
        await shutDown.value
        await run.value

        #expect(machine.shutdownLifts.allSatisfy { $0 > .seconds(15) && $0 <= .seconds(20) }, "the rest of the grace")
        #expect(machine.stops == 0, "not cut")
        #expect(machine.stopRequests == 1)
        #expect(coordinator.reports.last == .init(state: .stopped))
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    // The lift ends with the grace, and the hold it brings back is not the volume running out.
    @Test(.timeLimit(.minutes(1))) func namesTheGraceWhenTheGuestDoesNotShutDownInIt() async throws {
        let (runner, machine, run, coordinator) = try await machinePausedForRoom()
        machine.ignoreStopRequests()
        machine.holdAgainAfterEachLift(for: Self.volumeLow)

        await runner.shutDown(timeout: .seconds(2))
        await run.value

        #expect(machine.stops == 1)
        #expect(
            coordinator.reports.last
                == .init(
                    state: .stopped,
                    detail: "The guest did not shut down within 2 seconds, so the machine was turned off as by a "
                        + "power cut."))
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func cutsAMachineThatCannotLiftItsHold() async throws {
        let (runner, machine, run, coordinator) = try await machinePausedForRoom()
        machine.refuseShutdownLifts()
        machine.ignoreStopRequests()

        await runner.shutDown(timeout: .seconds(5))
        await run.value

        #expect(machine.shutdownLifts.count == 1 && machine.stopRequests == 0)
        #expect(coordinator.reports.suffix(2) == [Self.turningPausedOff, Self.cutForRoom])
    }

    @Test(.timeLimit(.minutes(1))) func stillCutsAMachinePausedForAFullVolume() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        machine.ignoreStopRequests()
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reports.last == Self.paused }

        await runner.shutDown()
        await run.value

        #expect(machine.shutdownLifts.isEmpty, "a guest waiting at its failed write cannot shut down")
        #expect(coordinator.reports.last == .init(state: .stopped, detail: Self.turnedOffWhilePaused))
    }

    @Test(.timeLimit(.minutes(1))) func asksAGuestPausedForRoomFromTheWindow() async throws {
        let (runner, machine, run, coordinator) = try await machinePausedForRoom()
        machine.ignoreStopRequests()

        try await runner.requestShutDown()

        #expect(machine.shutdownLifts == [.seconds(120)], "as long as the window says it asked")
        #expect(machine.stopRequests == 1)
        #expect(coordinator.reports.last == .init(state: .running, detail: VirtualMachineRunner.shutDownRequested))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func refusesTheWindowsShutDownWhenTheHoldCannotLift() async throws {
        let (runner, machine, run, _) = try await machinePausedForRoom()
        machine.refuseShutdownLifts()

        await #expect(throws: ServiceError.machinePaused(spec.id, Self.volumeLow.description, reason: Self.volumeLow)) {
            try await runner.requestShutDown()
        }
        #expect(machine.stopRequests == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func refusesThePersonsResumeWhilePausedForRoom() async throws {
        let (runner, machine, run, _) = try await machinePausedForRoom()

        await #expect(throws: ServiceError.notPausedByPerson(spec.id, Self.volumeLow.description)) {
            try await runner.resume()
        }
        #expect(machine.pauses.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // Also a wait that began before the hold (ADR-0073 point 2).
    @Test(.timeLimit(.minutes(1))) func refusesAWaitForTheAgentWhilePausedForRoom() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine { $0.isReachable = false }
        let paused = ServiceError.machinePaused(spec.id, Self.volumeLow.description, reason: Self.volumeLow)
        #expect(paused.description.contains("is nearly full; the machine continues once it has"))
        let waiting = Task { try await runner.waitForAgent(upTo: .seconds(20)) }
        try await Task.sleep(for: .milliseconds(100))

        machine.emit(.paused(Self.volumeLow))
        try await eventually { coordinator.reports.last == Self.pausedForRoom }

        let asked = ContinuousClock.now
        await #expect(throws: paused) { try await waiting.value }
        #expect(ContinuousClock.now - asked < .seconds(5), "at the hold, not at the wait's end")
        await #expect(throws: paused) { try await runner.waitForAgent(upTo: .seconds(1)) }
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.last == .running }
        #expect(try await runner.waitForAgent(upTo: .milliseconds(100)).agent == nil)
        machine.finish(with: .stopped)
        await run.value
    }

    // A start sent again after its first reached the agent may have started the program: it waits (ADR-0071 point 7).
    @Test(.timeLimit(.minutes(1))) func refusesANewProgramWhilePausedForRoom() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine(answerWait: .milliseconds(200))
        try await agentServes(runner)
        machine.guest.loseAnswers(of: "process/start")
        let request = GuestProcessRequest(["make"])
        let sent = GuestProcessID.makeProcess()
        await #expect {
            try await runner.guest(.startProcess(request, id: sent, again: false))
        } throws: { error in
            if case .guestAgentSilent = error as? ServiceError { true } else { false }
        }
        machine.emit(.paused(Self.volumeLow))
        try await eventually { coordinator.reports.last == Self.pausedForRoom }
        let paused = ServiceError.machinePaused(spec.id, Self.volumeLow.description, reason: Self.volumeLow)

        await #expect(throws: paused) {
            try await runner.guest(.startProcess(request, id: GuestProcessID.makeProcess(), again: false))
        }
        await #expect(throws: paused) {
            try await runner.guest(.startProcess(request, id: GuestProcessID.makeProcess(), again: true))
        }
        await #expect {
            try await runner.guest(.startProcess(request, id: sent, again: true))
        } throws: { error in
            guard case .guestAgentSilent(let silence) = error as? ServiceError else { return false }
            return silence.held == Self.volumeLow.description
        }
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.last == .running }
        try await agentServes(runner)
        guard case .process(let started) = try await runner.guest(.startProcess(request, id: sent, again: true))
        else { throw ServiceError.controlFailed("no start") }
        #expect(started.process == sent)
        #expect(machine.guest.spawns == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aWaitForTheAgentStandsStillWhileThePersonPauses() async throws {
        let (runner, machine, run, _) = try await runningMachine(answerWait: .milliseconds(200))
        try await runner.pause()

        let held = try await runner.waitForAgent(upTo: .milliseconds(300))
        #expect(held.agent == nil)
        #expect(held.silence.held == PauseReason.person.description)
        await #expect {
            try await runner.guest(
                .startProcess(GuestProcessRequest(["true"]), id: GuestProcessID.makeProcess(), again: true))
        } throws: { error in
            guard case .guestAgentSilent(let silence) = error as? ServiceError else { return false }
            return silence.held == PauseReason.person.description
        }
        try await runner.resume()
        #expect(try await runner.waitForAgent(upTo: .seconds(1)).agent == FakeGuestAgent.identity())
        #expect(machine.guest.spawns == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aWaitForTheAgentStandsStillWhileASnapshotHolds() async throws {
        let (runner, machine, run, _) = try await runningMachine(answerWait: .milliseconds(200))
        try await agentAnswers(runner)
        machine.holdSnapshots()
        let snapshot = Task { try await runner.snapshot(into: Self.snapshotFolder, includingMemory: false).isWhole }
        try await eventually { machine.snapshots.count == 1 }

        let held = try await runner.waitForAgent(upTo: .milliseconds(300))
        #expect(held.agent == nil)
        #expect(held.silence.held == VirtualMachineRunner.takingSnapshot)
        await #expect {
            try await runner.guest(
                .startProcess(GuestProcessRequest(["true"]), id: GuestProcessID.makeProcess(), again: true))
        } throws: { error in
            guard case .guestAgentSilent(let silence) = error as? ServiceError else { return false }
            return silence.held == VirtualMachineRunner.takingSnapshot
        }
        machine.releaseSnapshots()
        _ = try await snapshot.value
        #expect(try await runner.waitForAgent(upTo: .seconds(1)).agent == FakeGuestAgent.identity())
        #expect(machine.guest.spawns == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func refusesSnapshotsWhilePausedForRoom() async throws {
        let (runner, machine, run, _) = try await machinePausedForRoom()

        await #expect(throws: ServiceError.machinePaused(spec.id, Self.volumeLow.description, reason: Self.volumeLow)) {
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: false).isWhole
        }
        #expect(machine.snapshots.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }
}
