import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// What callers' actions leave down goes up when the machine pauses and when osmatesd goes away (ADR-0054), and what
// only one caller holds when its session ends (ADR-0074).
extension VirtualMachineRunnerTests {
    static let heldPoint = DisplayPoint(x: 40, y: 30)
    static let holding: [InputAction] = [.keyDown(.command), .keyDown(.a), .buttonDown(.left, at: heldPoint)]
    static let letGo: [InputAction] = [.keyUp(.a), .keyUp(.command), .buttonUp(.left, at: heldPoint)]

    func displayMachine() async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator)
    {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        return try await runningMachine(spec)
    }

    // While the guest still runs, which on Virtualization.framework is the only time its pointer takes a release.
    @Test(.timeLimit(.minutes(1))) func letsGoOfCallersKeysAndButtonsBeforeThePersonsPause() async throws {
        let (runner, machine, run, _) = try await displayMachine()
        try await runner.perform(Self.holding, by: .agent)
        machine.holdPauses()

        let pause = Task { try await runner.pause() }
        try await eventually { machine.pauses == ["pause"] }

        #expect(machine.performed == Self.holding + Self.letGo)
        machine.releasePauses()
        try await pause.value
        try await runner.resume()
        try await Task.sleep(for: .milliseconds(50))
        #expect(machine.performed == Self.holding + Self.letGo, "nothing is let go twice")
        machine.finish(with: .stopped)
        await run.value
    }

    // As the host's hold of an engine machine whose volume is full: its guest takes them as it runs again.
    @Test(.timeLimit(.minutes(1))) func letsGoOfCallersKeysAndButtonsWhenTheHostHoldsTheGuest() async throws {
        let (runner, machine, run, _) = try await displayMachine()
        try await runner.perform(Self.holding, by: .agent)

        machine.emit(.paused(Self.volumeFull))

        try await eventually { machine.performed == Self.holding + Self.letGo }
        machine.finish(with: .stopped)
        await run.value
    }

    // The input in flight finishes first, so that a key it presses goes up too.
    @Test(.timeLimit(.minutes(1))) func letsGoOfWhatAnInputInFlightPressesOnceItIsDone() async throws {
        let (runner, machine, run, coordinator) = try await displayMachine()
        machine.holdInput()
        let input = Task { try await runner.perform([.keyDown(.shift)], by: .agent) }
        try await eventually { machine.performed == [.keyDown(.shift)] }

        try await runner.pause()
        #expect(coordinator.reports.last?.pauseReason == .person, "the pause does not wait for the input")
        #expect(machine.performed == [.keyDown(.shift)])

        machine.releaseInput()
        try await input.value
        try await eventually { machine.performed == [.keyDown(.shift), .keyUp(.shift)] }
        machine.finish(with: .stopped)
        await run.value
    }

    // Every caller's session ended with the daemon; the window's keys are the person's, which the router lets go.
    @Test(.timeLimit(.minutes(1))) func letsGoOfCallersKeysAndButtonsWhenOsmatesdGoesAway() async throws {
        let (runner, machine, run, _) = try await displayMachine()
        try await runner.perform(Self.holding, by: .agent)
        machine.windowInput(.keyDown(.shift))
        try await eventually { machine.performed.last == .keyDown(.shift) }

        await runner.rejoin()

        try await eventually { machine.performed == Self.holding + [.keyDown(.shift)] + Self.letGo }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func letsGoOfACallersKeysAndButtonsWhenItsSessionEnds() async throws {
        let (runner, machine, run, _) = try await displayMachine()
        let other = InputCaller.client(UUID())
        let moved = DisplayPoint(x: 600, y: 400)
        try await runner.perform([.keyDown(.option), .buttonDown(.left, at: Self.heldPoint)], by: .agent)
        try await runner.perform([.keyDown(.shift), .move(to: moved)], by: other)
        let before = machine.performed

        await runner.callerEnded(.agent)

        #expect(Array(machine.performed.dropFirst(before.count)) == [.keyUp(.option), .buttonUp(.left, at: moved)])
        await runner.callerEnded(.agent)
        #expect(machine.performed.count == before.count + 2, "nothing goes up twice")
        await runner.callerEnded(other)
        #expect(machine.performed.last == .keyUp(.shift))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func keepsWhatAnotherCallerOrThePersonHolds() async throws {
        let (runner, machine, run, _) = try await displayMachine()
        machine.windowInput(.keyDown(.shift))
        try await eventually { machine.performed == [.keyDown(.shift)] }
        try await runner.perform([.keyDown(.shift), .keyDown(.control)], by: .agent)
        try await runner.perform([.keyDown(.control)], by: InputCaller.client(UUID()))

        await runner.callerEnded(.agent)

        #expect(machine.performed == [.keyDown(.shift), .keyDown(.shift), .keyDown(.control), .keyDown(.control)])
        machine.windowInput(.keyUp(.shift))
        try await eventually { machine.performed.last == .keyUp(.shift) }
        machine.finish(with: .stopped)
        await run.value
    }

    // The caller's input in flight runs to its end, within ADR-0066's budget, and what it pressed goes up after.
    @Test(.timeLimit(.minutes(1))) func letsGoOnceTheCallersInputInFlightIsDone() async throws {
        let (runner, machine, run, _) = try await displayMachine()
        machine.holdInput()
        let input = Task { try await runner.perform([.keyDown(.control)], by: .agent) }
        try await eventually { machine.performed == [.keyDown(.control)] }

        let ended = Task { await runner.callerEnded(.agent) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(machine.performed == [.keyDown(.control)], "the release waits for the input in flight")

        machine.releaseInput()
        try await input.value
        await ended.value
        #expect(machine.performed == [.keyDown(.control), .keyUp(.control)])
        machine.finish(with: .stopped)
        await run.value
    }

    // Where the pointer is, which may have moved since the button went down.
    @Test(.timeLimit(.minutes(1))) func letsGoOfAButtonWhereThePointerIs() async throws {
        let (runner, machine, run, _) = try await displayMachine()
        let moved = DisplayPoint(x: 700, y: 500)
        let actions: [InputAction] = [
            .buttonDown(.right, at: Self.heldPoint), .move(to: moved), .keyDown(.b), .keyUp(.b),
        ]
        try await runner.perform(actions, by: .agent)

        try await runner.pause()

        #expect(machine.performed == actions + [.buttonUp(.right, at: moved)])
        machine.finish(with: .stopped)
        await run.value
    }
}
