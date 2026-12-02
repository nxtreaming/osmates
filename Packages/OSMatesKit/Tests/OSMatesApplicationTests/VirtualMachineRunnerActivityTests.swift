import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// What a worker tells of its running machine's guest and process (ADR-0076).
extension VirtualMachineRunnerTests {
    static let activity = MachineActivity(
        elapsed: .milliseconds(5_000), guestCPUs: 4, guestBusy: 0.25, macCPU: 1.5, watts: 3.2)

    @Test(.timeLimit(.minutes(1))) func reportsTheMachinesActivity() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        #expect(try await runner.activity() == nil, "until the engine can tell")
        machine.setActivity(Self.activity)
        #expect(try await runner.activity() == Self.activity)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func reportsNoActivityWhilePaused() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        machine.setActivity(Self.activity)
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }
        #expect(try await runner.activity() == nil)
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.last == .running }
        #expect(try await runner.activity() == Self.activity)
        machine.finish(with: .stopped)
        await run.value
    }
}
