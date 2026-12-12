import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// The person's pause, the window's stops and its reports (ADR-0048).
extension VirtualMachineRunnerTests {
    // osmatesd's reply, and with it the library's yield of activation, comes after the window's change (ADR-0074).
    @Test func showWindowAnswersAfterTheWindow() async {
        let shown = Mutex(false)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages),
            showWindow: {
                try? await Task.sleep(for: .milliseconds(50))
                shown.withLock { $0 = true }
            })

        await runner.showWindow()

        #expect(shown.withLock { $0 })
    }

    @Test func pausesAndResumesTheMachine() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()

        try await runner.pause()

        #expect(machine.isPausedByPerson)
        #expect(coordinator.reports.last == Self.pausedByPerson)
        try await runner.pause()
        #expect(machine.pauses == ["pause"], "a second pause changes nothing")
        try await runner.resume()
        #expect(!machine.isPausedByPerson)
        #expect(coordinator.reports.last == .init(state: .running))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func reportsPausedWithThePersonsReason() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        let reports = await runner.reports()
        var iterator = reports.makeAsyncIterator()
        #expect(await iterator.next()?.state == .running)

        try await runner.pause()

        let paused = await iterator.next()
        #expect(paused?.state == .paused && paused?.pauseReason == .person)
        machine.finish(with: .stopped)
        await run.value
        var last: MachineReport?
        while let report = await iterator.next() { last = report }
        #expect(last?.state == .stopped, "the reports end with the machine")
    }

    @Test func setsTheGuestClockAfterAResume() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        try await eventually { await runner.agentStatus().guest != nil }
        try await runner.pause()
        #expect(machine.guest.clockSettings.count == 1, "the agent's first answer")

        try await runner.resume()

        try await eventually { machine.guest.clockSettings.count == 2 }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesAgentInputWhilePaused() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (runner, machine, run, _) = try await runningMachine(spec)
        try await runner.pause()
        let paused = ServiceError.machinePaused(spec.name, PauseReason.person.description, reason: .person)

        await #expect(throws: paused) { try await runner.perform([.type("a")], by: .agent) }
        await #expect(throws: paused) { try await runner.guest(.info) }
        #expect(machine.performed.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesResumeOfADiskFullHold() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }

        await #expect(throws: ServiceError.notPausedByPerson(spec.name, Self.fullVolume)) { try await runner.resume() }
        await #expect(throws: ServiceError.machinePaused(spec.name, Self.fullVolume, reason: Self.volumeFull)) {
            try await runner.requestShutDown()
        }
        #expect(machine.pauses.isEmpty && machine.stopRequests == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    // A snapshot that saves a paused machine's state lets no resume through until it ends.
    @Test func aResumeWaitsForASnapshotInFlight() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await runner.pause()
        machine.holdSnapshots()
        let snapshot = Task {
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: true).isWhole
        }
        try await eventually { machine.snapshots.count == 1 }

        let resume = Task { try await runner.resume() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(machine.pauses == ["pause"])

        machine.releaseSnapshots()
        #expect(try await snapshot.value)
        try await resume.value
        #expect(machine.pauses == ["pause", "resume"])
        #expect(coordinator.reports.last == .init(state: .running))
        machine.finish(with: .stopped)
        await run.value
    }

    // A network that goes away while the person paused the machine leaves it paused.
    @Test func aLostNetworkKeepsThePause() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await runner.pause()

        machine.emit(.networkLost("the network went away"))

        let detail = "\(PauseReason.person.description). Network connection lost: the network went away"
        try await eventually { coordinator.reports.last?.detail == detail }
        #expect(coordinator.reports.last == .init(state: .paused, detail: detail, pauseReason: .person))
        #expect(await runner.reports().first { _ in true }?.state == .paused)
        try await runner.resume()
        #expect(coordinator.reports.last == .init(state: .running))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesResumeOfARunningMachine() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        await #expect(throws: ServiceError.notPaused(spec.name)) { try await runner.resume() }
        machine.finish(with: .stopped)
        await run.value
    }

    // A paused guest cannot answer a flush, which would wait for its 60 seconds.
    @Test func snapshotsAPersonPausedMachineWithoutAFlush() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.holdsDiskFlushes = true
        try await runner.pause()

        let started = ContinuousClock.now
        let isWhole = try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: false).isWhole

        #expect(!isWhole, "crash-consistent")
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(machine.snapshots.count == 1)
        #expect(machine.isPausedByPerson, "it stays paused")
        machine.guest.holdsDiskFlushes = false
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesSnapshotsDuringTheStorageHold() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }

        await #expect(throws: ServiceError.machinePaused(spec.name, Self.fullVolume, reason: Self.volumeFull)) {
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: true).isWhole
        }
        #expect(machine.snapshots.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // The power button, also with an agent: its power/off closes the guest's apps without asking to save (ADR-0049).
    @Test func shutDownOfAPersonPausedMachineResumesAndAsks() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        try await eventually { await runner.agentStatus().guest != nil }
        try await runner.pause()

        try await runner.requestShutDown()
        await run.value

        #expect(machine.pauses == ["pause", "resume"])
        #expect(machine.stopRequests == 1 && machine.guest.powerOffs == 0)
    }

    // A guest may decline, as Windows does with unsaved work: the machine runs on, says so for a while, then that the
    // guest did not shut down (ADR-0060), and answers.
    @Test func aRequestKeepsTheMachineRunning() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            timing: VirtualMachineRunner.Timing(shutDownRequestShown: .milliseconds(200), startNetworkWindow: .zero),
            guestAgents: .success(FakeGuestAgent.packages))
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.first)
        machine.ignoreStopRequests()

        try await runner.requestShutDown()

        #expect(coordinator.reports.last == .init(state: .running, detail: VirtualMachineRunner.shutDownRequested))
        #expect(!coordinator.reportedStates.contains(.stopping))
        #expect(await runner.reports().first { _ in true }?.isShutDownRequested == true)
        try await eventually {
            coordinator.reports.last == .init(state: .running, detail: VirtualMachineRunner.shutDownUnanswered)
        }
        #expect(await runner.reports().first { _ in true }?.isShutDownUnanswered == true)
        try await eventually { coordinator.reports.last == .init(state: .running) }
        #expect(await runner.reports().first { _ in true }?.isShutDownUnanswered == false)
        machine.finish(with: .stopped)
        await run.value

        #expect(
            coordinator.reports.suffix(2) == [.init(state: .running), .init(state: .stopped)],
            "a stop after the notice is the guest's own (ADR-0072)")
    }

    // A stop asked for, which an installation does not take for Setup's end (ADR-0072).
    @Test func aGuestThatShutsDownWhenAskedReportsStoppingFirst() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()

        try await runner.requestShutDown()
        await run.value

        #expect(machine.stopRequests == 1)
        #expect(
            coordinator.reports.suffix(2) == [
                .init(state: .stopping, detail: VirtualMachineRunner.shutDownRequested), .init(state: .stopped),
            ])
    }

    @Test func aGuestThatStopsAfterAFailedPressStopsByItself() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        machine.failStopRequests()

        await #expect(throws: ServiceError.self) { try await runner.requestShutDown() }
        machine.finish(with: .stopped)
        await run.value

        #expect(!coordinator.reportedStates.contains(.stopping))
        #expect(coordinator.reports.last == .init(state: .stopped))
    }

    @Test func forceStopsAtOnce() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        machine.ignoreStopRequests()

        await runner.forceStop()
        await run.value

        #expect(machine.stopRequests == 0)
        #expect(coordinator.reportedStates.suffix(2) == [.stopping, .stopped])
    }

    @Test func releasesTheMachineWhenItStops() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        await runner.releaseMachine()
        #expect(await runner.machine != nil, "not while it runs")

        machine.finish(with: .stopped)
        await run.value
        await runner.releaseMachine()

        #expect(await runner.machine == nil)
    }

    @Test func reportsTheShownSize() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (runner, machine, run, _) = try await runningMachine(spec)
        var reports = await runner.reports().makeAsyncIterator()
        #expect(await reports.next()?.display == DisplaySpec(width: 800, height: 600))

        machine.emit(.displayChanged(DisplaySpec(width: 1024, height: 768)))

        // A report of another change can come first, with the size it had.
        var shown: DisplaySpec?
        while let report = await reports.next() {
            shown = report.display
            if shown == DisplaySpec(width: 1024, height: 768) { break }
        }
        #expect(shown == DisplaySpec(width: 1024, height: 768))
        machine.finish(with: .stopped)
        await run.value
    }
}
