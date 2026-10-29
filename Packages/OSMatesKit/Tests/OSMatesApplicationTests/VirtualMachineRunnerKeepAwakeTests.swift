import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The worker keeps the Mac from idle sleep while a machine with the setting starts, runs or stops; a pause, the Mac's
// sleep and a stop let go (ADR-0109).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerKeepAwakeTests {
    func eventually(_ condition: () async -> Bool) async throws {
        try await HostSleepWorld.eventually(condition)
    }

    @Test func keepsTheMacAwakeOnlyWhileTheGuestRuns() async throws {
        var spec = Fixtures.spec()
        spec.keepsMacAwake = true
        let world = HostSleepWorld(spec: spec)
        let assertion = world.idleSleep
        let (machine, run) = try await world.run()

        #expect(assertion.states == [true], "from the start")
        #expect(assertion.reasons.first == "OSMates keeps the Mac awake while alpine runs")
        try await world.runner.pause()
        #expect(!assertion.prevents)
        try await world.runner.resume()
        #expect(assertion.prevents)
        #expect(await world.runner.takeHostSleepHold() == .held)
        await world.runner.reportHostSleep()
        #expect(!assertion.prevents, "while the Mac sleeps")
        await world.runner.hostAwoke()
        try await eventually { assertion.prevents && world.coordinator.reports.last?.state == .running }
        try await world.runner.apply(.keepsMacAwake(false))
        #expect(!assertion.prevents)
        try await world.runner.apply(.keepsMacAwake(true))
        try await eventually { assertion.prevents }

        machine.ignoreStopRequests()
        machine.guest.powerOffOutcome = .ignored
        let stop = Task { await world.runner.shutDown(timeout: .milliseconds(300)) }
        try await eventually { world.coordinator.reportedStates.last == .stopping }
        #expect(assertion.prevents, "while it stops")
        await stop.value
        await run.value
        #expect(!assertion.prevents)
    }

    @Test func letsTheMacSleepWithoutTheSetting() async throws {
        let world = HostSleepWorld()
        let (machine, run) = try await world.run()
        try await world.runner.pause()
        try await world.runner.resume()
        machine.finish(with: .stopped)
        await run.value

        #expect(world.idleSleep.states.isEmpty)
    }

    // A machine's own name, cut so that pmset's listing stays readable.
    @Test func namesTheMachineInTheReason() async throws {
        var spec = Fixtures.spec(name: String(repeating: "m", count: 80))
        spec.keepsMacAwake = true
        let world = HostSleepWorld(spec: spec)
        let (machine, run) = try await world.run()

        #expect(
            world.idleSleep.reasons == ["OSMates keeps the Mac awake while \(String(repeating: "m", count: 64)) runs"])
        machine.finish(with: .stopped)
        await run.value
    }
}
