import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// The watchdog's stop is `vm stop`'s, forced past its bound unless Windows works on its shutdown; its start is as the
// run had it (ADR-0158).
extension VirtualMachineSupervisorTests {
    @Test func aWatchdogRestartStopsThenStartsWithTheRunsChoices() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.startMachine(
            named: "dev", options: StartOptions(opensWindow: false, withoutNetwork: true))
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        let control = control
        let stopsBeforeAccepted = Locked<Int?>(nil)

        let restart = Task {
            try await supervisor.restartForWatchdog(machine) {
                stopsBeforeAccepted.withLock { $0 = control.stopCount }
            }
        }
        try await eventually { control.stopCount == 1 }
        #expect(stopsBeforeAccepted.value == 0, "accepted before its stop")
        #expect(control.powerOffCount == 0, "the guest is asked first")
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)

        #expect(try await restart.value?.state == .starting)
        #expect(launcher.launched == [machine.id, machine.id])
        let assignment = try await supervisor.checkIn(
            machine.id, worker: FakeWorkerLauncher.firstWorker + 1, control: control)
        #expect(!assignment.opensWindow)
        #expect(assignment.spec.network == nil)
    }

    @Test func aWatchdogRestartForcesAGuestThatDoesNotShutDown() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        let restart = Task { try await supervisor.restartForWatchdog(machine) {} }
        try await eventually { control.stopCount == 1 }
        try await eventually { control.powerOffCount == 1 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)

        #expect(try await restart.value?.state == .starting)
        #expect(launcher.launched.count == 2)
    }

    @Test func aWatchdogRestartForcesAWorkerThatDoesNotTakeTheStop() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.onStop = { throw ServiceError.controlFailed("the worker's connection ended") }

        let restart = Task { try await supervisor.restartForWatchdog(machine) {} }
        try await eventually { control.powerOffCount == 1 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)

        #expect(try await restart.value?.state == .starting)
    }

    // ADR-0060 point 2: the worker alone ends a wait for Windows, by its stall and its cap. Once the wait ends, the
    // bound counts again.
    @Test func aWatchdogRestartLeavesAWindowsAtWorkToTheWorker() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(600))
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        let restart = Task { try await supervisor.restartForWatchdog(machine) {} }
        try await eventually { control.stopCount == 1 }
        try await supervisor.report(
            .stopping, detail: "Windows is installing updates",
            shutdownWait: ShutdownWait(work: .installingUpdates, percent: 19, since: .now), for: machine.id)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(control.powerOffCount == 0, "not forced while Windows works")

        try await supervisor.report(.stopping, detail: nil, for: machine.id)
        try await Task.sleep(for: .milliseconds(150))
        #expect(control.powerOffCount == 0, "the bound counts from the wait's end")
        try await eventually { control.powerOffCount == 1 }
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)

        #expect(try await restart.value?.state == .starting)
    }

    @Test func aWatchdogRestartOfAWindowsAtWorkStartsOnceTheWorkerEndsIt() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        let restart = Task { try await supervisor.restartForWatchdog(machine) {} }
        try await eventually { control.stopCount == 1 }
        try await supervisor.report(
            .stopping, detail: "Windows is still shutting down",
            shutdownWait: ShutdownWait(work: .shuttingDown, since: .now), for: machine.id)
        try await Task.sleep(for: .milliseconds(600))
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)

        #expect(try await restart.value?.state == .starting)
        #expect(control.powerOffCount == 0)
    }

    @Test func aWatchdogStopForcesPastTheBoundAndStartsNothing() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        let stop = Task { try await supervisor.stopForWatchdog(machine) }
        try await eventually { control.powerOffCount == 1 }
        #expect(control.stopCount == 1, "the guest was asked first")
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await stop.value

        #expect(launcher.launched.count == 1)
        #expect(try await supervisor.virtualMachines().first?.state == .stopped)
    }

    @Test func aWatchdogStopLeavesAWindowsAtWorkToTheWorker() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(300))
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        let stop = Task { try await supervisor.stopForWatchdog(machine) }
        try await eventually { control.stopCount == 1 }
        try await supervisor.report(
            .stopping, detail: "Windows is installing updates",
            shutdownWait: ShutdownWait(work: .installingUpdates, percent: 40, since: .now), for: machine.id)
        try await Task.sleep(for: .milliseconds(900))
        #expect(control.powerOffCount == 0, "not forced while Windows works")
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(7)
        try await stop.value

        #expect(control.powerOffCount == 0)
        #expect(launcher.launched.count == 1)
    }

    @Test func aWatchdogLeavesAMachineThatDoesNotRun() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        let accepted = Locked(false)

        await #expect(throws: ServiceError.machineNotRunning("dev")) {
            try await supervisor.restartForWatchdog(machine) { accepted.withLock { $0 = true } }
        }
        await #expect(throws: ServiceError.machineNotRunning("dev")) { try await supervisor.stopForWatchdog(machine) }
        #expect(launcher.launched.isEmpty)
        #expect(!accepted.value, "a refusal is no restart")
    }
}
