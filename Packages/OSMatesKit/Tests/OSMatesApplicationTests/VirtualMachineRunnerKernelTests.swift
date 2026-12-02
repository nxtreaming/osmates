import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// What the guest's kernel console told of its faults (ADR-0073).
extension VirtualMachineRunnerTests {
    static let panic = GuestKernelFault(kind: .panic, message: "sysrq triggered crash")
    static let panicHalted = GuestKernelFault(kind: .panicHalted, message: "sysrq triggered crash")
    // The detail is OSMates' words; the kernel's are in the event and the console log (ADR-0102).
    static let panicked = FakeWorkerCoordinator.Report(
        state: .failed,
        detail: "The guest's kernel panicked; its event and the console log hold the kernel's message. OSMates turned "
            + "the machine off.")

    @Test(.timeLimit(.minutes(1))) func recordsAPanicAndRunsOn() async throws {
        let (_, machine, run, coordinator) = try await machineWithAnAgent()

        machine.emit(.guestKernelFault(Self.panic))
        try await eventually { coordinator.events.contains(.guestKernelFault(Self.panic)) }

        #expect(coordinator.reportedStates.last == .running)
        #expect(machine.stops == 0, "the guest's crash kernel or reboot comes after this line")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func turnsOffAMachineWhoseKernelHalts() async throws {
        let (_, machine, run, coordinator) = try await machineWithAnAgent()

        machine.emit(.guestKernelFault(Self.panic))
        machine.emit(.guestKernelFault(Self.panicHalted))
        await run.value

        #expect(machine.stops == 1)
        #expect(coordinator.reports.last == Self.panicked)
        #expect(coordinator.events.contains(.guestKernelFault(Self.panic)), "the event keeps the kernel's message")
        #expect(!coordinator.events.contains(.guestKernelFault(Self.panicHalted)), "the state says it")
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    // A Virtualization.framework guest that restarts after its panic ends its machine.
    @Test(.timeLimit(.minutes(1))) func failsAMachineThatStopsAfterAPanic() async throws {
        let (_, machine, run, coordinator) = try await machineWithAnAgent()

        machine.emit(.guestKernelFault(Self.panic))
        try await eventually { coordinator.events.contains(.guestKernelFault(Self.panic)) }
        machine.finish(with: .stopped)
        await run.value

        #expect(coordinator.reports.last == Self.panicked)
    }

    // A stop OSMates asked for after a panic line, as by `vm stop`, ends as that stop.
    @Test(.timeLimit(.minutes(1))) func stopsAMachineAskedToAfterAPanic() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.unavailable)
        machine.emit(.guestKernelFault(Self.panic))
        try await eventually { coordinator.events.contains(.guestKernelFault(Self.panic)) }

        await runner.shutDown(timeout: .seconds(30))
        await run.value

        #expect(machine.stopRequests == 1 && machine.stops == 0)
        #expect(coordinator.reports.last == .init(state: .stopped))
    }

    // The same through the window's Shut Down.
    @Test(.timeLimit(.minutes(1))) func shutsDownAMachineFromItsWindowAfterAPanic() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.unavailable)
        machine.emit(.guestKernelFault(Self.panic))
        try await eventually { coordinator.events.contains(.guestKernelFault(Self.panic)) }

        try await runner.requestShutDown()
        await run.value

        #expect(machine.stopRequests == 1 && machine.stops == 0)
        #expect(coordinator.reports.last == .init(state: .stopped))
    }

    // On the engine a guest's restart after its panic is the guest's own.
    @Test(.timeLimit(.minutes(1))) func keepsAGuestThatRestartsAfterItsPanic() async throws {
        let (_, machine, run, coordinator) = try await machineWithAnAgent()

        machine.emit(.guestKernelFault(Self.panic))
        machine.emit(.restarted(lastScreen: nil))
        try await eventually { coordinator.events.contains { if case .restarted = $0 { true } else { false } } }
        machine.finish(with: .stopped)
        await run.value

        #expect(coordinator.reports.last == .init(state: .stopped))
    }

    @Test(.timeLimit(.minutes(1))) func recordsAnOopsAndADiskErrorAndRunsOn() async throws {
        let (_, machine, run, coordinator) = try await machineWithAnAgent()
        let oops = GuestKernelFault(kind: .oops, message: "Internal error: Oops: 0000000096000004 [#1] SMP")
        let disk = GuestKernelFault(kind: .storage, message: "I/O error, dev vda, sector 2048")

        machine.emit(.guestKernelFault(oops))
        machine.emit(.guestKernelFault(disk))
        try await eventually { coordinator.events.contains(.guestKernelFault(disk)) }

        #expect(coordinator.events.contains(.guestKernelFault(oops)))
        #expect(coordinator.reportedStates.last == .running && machine.stops == 0)
        machine.finish(with: .stopped)
        await run.value
        #expect(coordinator.reports.last == .init(state: .stopped))
    }

    // A guest that panics while asked to shut down never will: the machine is turned off at once.
    @Test(.timeLimit(.minutes(1))) func takesAHaltDuringAStop() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent(.unavailable)
        machine.ignoreStopRequests()

        let started = ContinuousClock.now
        let shutDown = Task { await runner.shutDown(timeout: .seconds(30)) }
        try await eventually { machine.stopRequests == 1 }
        machine.emit(.guestKernelFault(Self.panic))
        machine.emit(.guestKernelFault(Self.panicHalted))
        await shutDown.value
        await run.value

        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(coordinator.reports.last == Self.panicked)
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    // The console's last lines reach the runner after a Force Stop turned the machine off: they change nothing.
    @Test(.timeLimit(.minutes(1))) func ignoresFaultsAfterTheStop() async throws {
        let (runner, machine, run, coordinator) = try await machineWithAnAgent()
        machine.emitAtStop([.guestKernelFault(Self.panic), .guestKernelFault(Self.panicHalted)])

        await runner.forceStop()
        await run.value

        #expect(machine.stops == 1)
        #expect(!coordinator.events.contains(.guestKernelFault(Self.panic)))
        #expect(coordinator.reports.last == .init(state: .stopped))
        Self.expectNothingAfterTheFinalReport(coordinator)
    }
}
