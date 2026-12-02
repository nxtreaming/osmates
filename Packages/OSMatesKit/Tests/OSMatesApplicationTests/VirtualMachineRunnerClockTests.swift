import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Windows on the engine reads its real-time clock as local time and does not write it, so the worker keeps the clock
// at the zone the agent reports (ADR-0065).
extension VirtualMachineRunnerTests {
    static func zone(_ seconds: Int) -> @Sendable (FakeGuestAgent) -> Void {
        { $0.session.utcOffset = seconds }
    }

    @Test(.timeLimit(.minutes(1))) func keepsWindowsZoneInTheClock() async throws {
        let (runner, machine, run, _) = try await windowsMachine(before: Self.zone(25200))
        try await eventually { await runner.agentStatus().guest != nil }
        try await eventually { machine.realTimeClockOffsets == [RealTimeClockOffset(seconds: 25200)] }
        #expect(machine.guest.clockSettings.count == 1)

        machine.guest.session.utcOffset = -25200
        try await eventually { machine.realTimeClockOffsets.map(\.seconds) == [25200, -25200] }
        machine.finish(with: .stopped)
        await run.value
    }

    // With the heartbeat an hour away, the agent's first answer and the stop read the zone. The guest powers off
    // before power/off is answered, so only a read before it loads the clock.
    @Test(.timeLimit(.minutes(1))) func readsWindowsZoneAtTheFirstAnswerAndBeforeAStop() async throws {
        var timing = Self.windowsTiming()
        timing.heartbeatInterval = .seconds(3600)
        let (runner, machine, run, _) = try await windowsMachine(timing: timing, before: Self.zone(0))
        try await eventually { machine.realTimeClockOffsets == [RealTimeClockOffset(seconds: 0)] }

        machine.guest.session.utcOffset = 3600
        machine.guest.powerOffOutcome = .powersOffUnanswered
        await runner.shutDown(timeout: .seconds(5))
        await run.value
        #expect(machine.guest.powerOffs == 1)
        #expect(machine.realTimeClockOffsets.map(\.seconds) == [0, 3600])
    }

    // The zone's read and power/off share the wait for the agent, so an agent that does not answer the read gets the
    // power button as soon as one that does not answer power/off (ADR-0049).
    @Test(.timeLimit(.minutes(1))) func pressesThePowerButtonWhenTheZoneIsNotRead() async throws {
        var timing = Self.windowsTiming()
        timing.heartbeatInterval = .seconds(3600)
        let (runner, machine, run, coordinator) = try await windowsMachine(timing: timing, before: Self.zone(0))
        try await eventually { machine.realTimeClockOffsets == [RealTimeClockOffset(seconds: 0)] }

        machine.guest.session.utcOffset = 3600
        machine.guest.holdsSessionState = true
        await runner.shutDown(timeout: .seconds(5))
        await run.value
        #expect(machine.guest.powerOffs == 0)
        #expect(machine.stopRequests == 1)
        #expect(coordinator.reports.contains { $0.detail?.contains("did not answer within") == true })
        #expect(machine.realTimeClockOffsets.map(\.seconds) == [0])
    }

    // Windows reports no offset for a zone it cannot read.
    @Test(.timeLimit(.minutes(1))) func leavesTheClockWhenWindowsReportsNoZone() async throws {
        let (runner, machine, run, _) = try await windowsMachine()
        try await eventually { await runner.agentStatus().guest != nil }
        try await Task.sleep(for: .milliseconds(100))

        await runner.shutDown(timeout: .seconds(5))
        await run.value
        #expect(machine.guest.powerOffs == 1)
        #expect(machine.realTimeClockOffsets.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func leavesTheClockForAnOffsetBeyondAnyZone() async throws {
        let (runner, machine, run, _) = try await windowsMachine(before: Self.zone(14 * 3600 + 1))
        try await eventually { await runner.agentStatus().guest != nil }
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.realTimeClockOffsets.isEmpty)

        machine.guest.session.utcOffset = -12 * 3600
        try await eventually { machine.realTimeClockOffsets.map(\.seconds) == [-43200] }
        machine.finish(with: .stopped)
        await run.value
    }

    // Linux reads the engine's clock as UTC.
    @Test(.timeLimit(.minutes(1))) func leavesALinuxClockAtUTC() async throws {
        let (runner, machine, run, _) = try await windowsMachine(system: .linux, before: Self.zone(25200))
        try await eventually { await runner.agentStatus().guest != nil }
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.realTimeClockOffsets.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // A guest that restarts reads the clock's whole seconds again, so its time is set again; the clock keeps its zone.
    @Test(.timeLimit(.minutes(1))) func setsTheClockAgainAfterTheGuestRestarts() async throws {
        let (runner, machine, run, _) = try await windowsMachine(before: Self.zone(25200))
        try await eventually { await runner.agentStatus().guest != nil }
        #expect(machine.guest.clockSettings.count == 1)
        let connections = machine.guestAgentConnections

        let restarted = Date.now
        machine.emit(.restarted(lastScreen: nil))
        machine.guest.disconnect()
        try await eventually { machine.guest.clockSettings.count == 2 }
        #expect(try #require(machine.guest.clockSettings.last).date >= restarted)
        #expect(machine.guestAgentConnections > connections)
        #expect(machine.realTimeClockOffsets.map(\.seconds) == [25200])
        machine.finish(with: .stopped)
        await run.value
    }
}
