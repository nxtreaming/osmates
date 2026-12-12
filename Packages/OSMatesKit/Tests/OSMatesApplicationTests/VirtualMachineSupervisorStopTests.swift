import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// Forced stops, and the stops of machines whose disk is thrown away or replaced (ADR-0060).
extension VirtualMachineSupervisorTests {
    func checkedIn(_ supervisor: VirtualMachineSupervisor, worker: Int32 = 4242) async throws -> VirtualMachineSpec {
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        return spec
    }

    @Test func aForcedStopPowersOffWithoutTheGuest() async throws {
        let supervisor = makeSupervisor()
        let spec = try await checkedIn(supervisor)

        try await supervisor.stop(spec.id, force: true)

        #expect(control.powerOffCount == 1)
        #expect(control.stopCount == 0 && launcher.forceTerminated.isEmpty)
        #expect(try await supervisor.virtualMachines().first?.state == .stopping)
    }

    // The power-off's bound counts on a clock only the test moves: the stop waits for the worker until it passes, and
    // no longer.
    @Test func aWorkerThatDoesNotAnswerIsForceQuit() async throws {
        let clock = ManualClock()
        let supervisor = makeSupervisor(powerOffTimeout: .milliseconds(100), clock: clock)
        let spec = try await checkedIn(supervisor)
        control.powerOffHangs = true

        let stopping = Task { [spec] in try await supervisor.stop(spec.id, force: true) }
        defer { stopping.cancel() }
        #expect(
            try await Waiting.until(on: ContinuousClock(), timeout: .seconds(30), every: .milliseconds(5)) {
                control.powerOffCount == 1 && clock.sleepers == 1
            })
        clock.advance(by: .milliseconds(99))
        #expect(clock.sleepers == 1, "the power-off's bound has not passed")
        #expect(launcher.forceTerminated.isEmpty, "the stop waits for the power-off")
        clock.advance(by: .milliseconds(1))
        _ = try await Self.value(of: stopping)

        #expect(launcher.forceTerminated == [4242] && launcher.killed.isEmpty)
        let status = try #require(try await supervisor.virtualMachines().first)
        #expect(status.state == .stopped)
        #expect(status.detail == "Powered off; the worker did not answer and was force-quit.")
    }

    @Test func aWorkerThatRefusesThePowerOffIsForceQuit() async throws {
        let supervisor = makeSupervisor()
        let spec = try await checkedIn(supervisor)
        control.onPowerOff = { throw ServiceError.workerNotReady(spec.name) }

        try await supervisor.stop(spec.id, force: true)

        #expect(control.powerOffCount == 1)
        #expect(launcher.forceTerminated == [4242] && launcher.killed.isEmpty)
    }

    // The worker's SIGTERM handler has a bound of its own; a worker past it is killed, as launchd does.
    @Test func aForceQuitWorkerThatOutlastsItsBoundIsKilled() async throws {
        let supervisor = makeSupervisor(powerOffTimeout: .milliseconds(100), forceQuitTimeout: .milliseconds(300))
        let spec = try await checkedIn(supervisor)
        control.powerOffHangs = true
        launcher.outlastForceQuit(4242)

        let started = ContinuousClock.now
        try await supervisor.stop(spec.id, force: true)

        #expect(ContinuousClock.now - started >= .milliseconds(400))
        #expect(launcher.forceTerminated == [4242] && launcher.killed == [4242])
        let status = try #require(try await supervisor.virtualMachines().first)
        #expect(status.state == .stopped)
        #expect(status.detail == "Powered off; the worker did not answer and was force-quit.")
    }

    @Test func aForcedStopOfAMacInstallationIsRefused() async throws {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec()
        spec.name = "mac"
        spec.boot = .macOS(
            MacOSBoot(
                hardwareModel: URL(filePath: "/fake/hardware-model.bin"),
                auxiliaryStorage: URL(filePath: "/fake/auxiliary-storage.bin"),
                restoreImage: URL(filePath: "/fake/restore.ipsw")))
        spec.disks = [DiskSpec(image: URL(filePath: "/fake/disk.img"))]
        spec.display = DisplaySpec(width: 1024, height: 768)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)

        await #expect(
            throws: ServiceError.controlFailed(
                "mac is installing macOS; a stop that is not forced cancels the installation.")
        ) { try await supervisor.stop(spec.id, force: true) }

        #expect(control.powerOffCount == 0 && launcher.forceTerminated.isEmpty)
    }

    @Test func aForcedStopOfAMachineWithoutAWorkerIsNotReady() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)

        await #expect(throws: ServiceError.workerNotReady(spec.name)) {
            try await supervisor.stop(spec.id, force: true)
        }
        #expect(control.powerOffCount == 0)
    }

    // A machine already shutting down is waited for as any stop, and forced only past the old bound (ADR-0064 point 20).
    @Test func aRevertOfAMachineThatShutsDownForcesOnlyPastTheOldBound() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await supervisor.report(.stopping, detail: nil, for: machine.id)

        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        try await eventually { control.stopCount == 1 }
        #expect(control.powerOffCount == 0, "a plain stop first")
        try await eventually { control.powerOffCount == 1 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        let status = try await revert.value.status

        #expect(status.state == .stopped, "it was shutting down, so it stays stopped")
        #expect(await store.reverts.map(\.machine) == [machine.id])
    }

    @Test func aRevertOfAMachineWhoseShutdownEndsIsNotForced() async throws {
        let supervisor = makeSupervisor(stopTimeout: .seconds(5))
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await supervisor.report(.stopping, detail: nil, for: machine.id)

        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        try await eventually { control.stopCount == 1 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        _ = try await revert.value

        #expect(control.powerOffCount == 0)
    }

    // The worker takes the power-off and never ends the machine.
    @Test func aRevertOfAMachineThatDoesNotTurnOffRevertsNothing() async throws {
        let supervisor = makeSupervisor(turnOffWait: .milliseconds(300))
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let taken = control.snapshots.count

        await #expect(throws: ServiceError.controlFailed("dev did not turn off.")) {
            try await supervisor.revert("dev", to: "clean")
        }

        #expect(control.powerOffCount == 1 && control.stopCount == 0)
        #expect(control.snapshots.count == taken + 1, "the policy's snapshot first")
        #expect(await store.reverts.isEmpty)
        launcher.exit(7)
    }

    @Test func aCancelledRevertRevertsNothing() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        try await eventually { control.powerOffCount == 1 }
        let cancelled = ContinuousClock.now

        revert.cancel()

        await #expect(throws: CancellationError.self) { try await revert.value }
        #expect(ContinuousClock.now - cancelled < .seconds(1))
        #expect(await store.reverts.isEmpty)
        launcher.exit(7)
    }

    @Test func anEphemeralStopForcesOnlyPastTheOldBound() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "scratch", isEphemeral: true))
        try await run(clone, in: supervisor, worker: 8)

        try await supervisor.stop(clone.id)

        #expect(control.stopCount == 1 && control.powerOffCount == 0)
        try await eventually { control.powerOffCount == 1 }
    }

    // ADR-0064: a stop goes through the worker's session, which can fail where a quit could not.
    @Test func anEphemeralStopTheWorkerDoesNotTakeIsForcedPastTheBound() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "scratch", isEphemeral: true))
        try await run(clone, in: supervisor, worker: 8)
        control.onStop = { throw ServiceError.controlFailed("the worker's connection ended") }

        await #expect(throws: ServiceError.self) { try await supervisor.stop(clone.id) }

        try await eventually { control.powerOffCount == 1 }
    }

    @Test func aStopOfAKeptMachineIsNeverForced() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(100))
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        try await supervisor.stop(machine.id)
        try await Task.sleep(for: .milliseconds(400))

        #expect(control.powerOffCount == 0)
    }

    // A creation's end does not wait for Windows: its disk is discarded (ADR-0063).
    @Test func deletingAnInstallingCreationPowersItOffAtOnce() async throws {
        let supervisor = makeSupervisor(stopTimeout: .seconds(5))
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        exitsOnPowerOff()
        let started = ContinuousClock.now

        try await supervisor.deleteMachine(named: "win")
        _ = try? await creation.value

        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(control.powerOffCount == 1 && control.stopCount == 0 && launcher.forceTerminated.isEmpty)
    }

    @Test func showsTheScreenOfAStopThatWaitsForWindows() async throws {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec()
        spec.display = DisplaySpec(width: 1024, height: 768)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        try await supervisor.stop(spec.id)
        await #expect(throws: ServiceError.machineStopping(spec.name)) { try await supervisor.screenshot(of: spec.id) }
        try await supervisor.report(
            .stopping, detail: "Windows is installing updates",
            shutdownWait: ShutdownWait(work: .installingUpdates, since: .now), for: spec.id)

        _ = try await supervisor.screenshot(of: spec.id)
        _ = try await supervisor.displayState(of: spec.id)
    }

    @Test func aReportCarriesTheShutdownWait() async throws {
        let supervisor = makeSupervisor()
        let spec = try await checkedIn(supervisor)
        let wait = ShutdownWait(work: .installingUpdates, percent: 19, since: .now)

        try await supervisor.report(
            .stopping, detail: "Windows is installing updates", shutdownWait: wait, for: spec.id)
        #expect(try await supervisor.virtualMachines().first?.shutdownWait == wait)
        try await supervisor.report(.stopped, detail: nil, for: spec.id)

        #expect(try await supervisor.virtualMachines().first?.shutdownWait == nil)
        let details = try await supervisor.events(after: nil, of: spec.id.description, waiting: .zero).map(\.kind)
        #expect(details.contains(.state(.stopping, detail: "Windows is installing updates")))
    }
}
