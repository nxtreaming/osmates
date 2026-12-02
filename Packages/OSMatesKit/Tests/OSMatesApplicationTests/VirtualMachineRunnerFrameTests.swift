import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The worker compares an input's frame with the display before the agent's pointer approaches and again in the
// machine's read that scales the points; keys and the person's input go regardless (ADR-0108).
extension VirtualMachineRunnerTests {
    static let framedClick = InputAction.click(at: DisplayPoint(x: 600, y: 500), button: .left, count: 1, modifiers: [])

    func outdated(_ frame: FrameID, _ width: Int, _ height: Int, resizing: Bool = false) -> ServiceError {
        .frameOutdated(machine: nil, frame: frame, width: width, height: height, isResizing: resizing)
    }

    // The Dock tile's look, which captures nothing: the machine's count while it runs, none once it stopped (ADR-0009).
    @Test func theCountedFrameIsTheMachinesWhileItRuns() async throws {
        let watched = try await watchedMachine()
        let shown = try await watched.runner.displayState().frame

        #expect(await watched.runner.countedFrame() == shown)
        #expect(watched.machine.screenshotSizes.isEmpty)
        await watched.end()
        #expect(await watched.runner.countedFrame() == nil)
    }

    @Test func anAgentsClickOfTheShownEpochReachesTheEngine() async throws {
        let watched = try await watchedMachine()
        let frame = try await watched.runner.displayState().frame

        try await watched.runner.perform([Self.framedClick], by: .agent, origin: .agent, frame: frame)

        #expect(watched.machine.performed == [Self.framedClick])
        #expect(watched.machine.performedFrames == [frame])
        await watched.end()
    }

    @Test func anOlderEpochIsRefusedBeforeThePointerApproaches() async throws {
        let watched = try await watchedMachine()
        let shown = try await watched.runner.displayState().frame
        let old = FrameID(epoch: shown.epoch.next(), number: shown.number)

        await #expect(throws: outdated(old, 800, 600)) {
            try await watched.runner.perform([Self.framedClick], by: .agent, origin: .agent, frame: old)
        }

        #expect(watched.presenter.approached.isEmpty && watched.machine.performed.isEmpty)
        try await watched.runner.perform([.press(Keystroke(.a))], by: .agent, origin: .agent, frame: old)
        #expect(watched.machine.performed == [.press(Keystroke(.a))], "keys go with any frame")
        await watched.end()
    }

    @Test func refusesWhileTheDisplayResizes() async throws {
        let watched = try await watchedMachine()
        let frame = try await watched.runner.displayState().frame
        watched.machine.beginResize()

        await #expect(throws: outdated(frame, 800, 600, resizing: true)) {
            try await watched.runner.perform([Self.framedClick], by: .agent, origin: .agent, frame: frame)
        }
        #expect(watched.machine.performed.isEmpty)
        await watched.end()
    }

    // The machine's own read during the send refuses a size the display took while the pointer approached.
    @Test func aSizeShownDuringTheApproachIsRefusedAtTheSend() async throws {
        let watched = try await watchedMachine()
        let frame = try await watched.runner.displayState().frame
        watched.presenter.holdApproaches()

        let call = Task {
            try await watched.runner.perform([Self.framedClick], by: .agent, origin: .agent, frame: frame)
        }
        try await eventually { watched.presenter.approached.count == 1 }
        watched.machine.endResize(width: 1024, height: 768)
        watched.presenter.releaseApproaches()

        await #expect(throws: outdated(frame, 1024, 768)) { try await call.value }
        #expect(watched.machine.performed.isEmpty && watched.machine.performedFrames == [frame])
        await watched.end()
    }

    // A modified move refused at its send lets go of the modifier its step pressed.
    @Test func aStepRefusedPartWayLetsGoOfWhatItPressed() async throws {
        let watched = try await watchedMachine()
        let frame = try await watched.runner.displayState().frame
        let move = InputAction.move(to: DisplayPoint(x: 600, y: 500))
        watched.presenter.holdApproaches()

        let call = Task {
            try await watched.runner.perform(
                [.keyDown(.shift), move, .keyUp(.shift)], by: .agent, origin: .agent, frame: frame)
        }
        try await eventually { watched.presenter.approached.count == 1 }
        watched.machine.endResize(width: 1024, height: 768)
        watched.presenter.releaseApproaches()

        await #expect(throws: outdated(frame, 1024, 768)) { try await call.value }
        #expect(watched.machine.performed == [.keyDown(.shift), .keyUp(.shift)])
        #expect(watched.machine.performedFrames == [frame, frame, nil])
        await watched.runner.callerEnded(.agent)
        #expect(watched.machine.performed.count == 2, "nothing is left down")
        await watched.end()
    }

    // A release refused at its send stays the caller's, whose end lets go of it.
    @Test func aRefusedReleaseStaysHeld() async throws {
        let watched = try await watchedMachine()
        let frame = try await watched.runner.displayState().frame
        let point = DisplayPoint(x: 600, y: 500)
        try await watched.runner.perform([.buttonDown(.left, at: point)], by: .agent, origin: .agent, frame: frame)
        watched.presenter.holdApproaches()

        let call = Task {
            try await watched.runner.perform([.buttonUp(.left, at: point)], by: .agent, origin: .agent, frame: frame)
        }
        try await eventually { watched.presenter.approached.count == 2 }
        watched.machine.endResize(width: 1024, height: 768)
        watched.presenter.releaseApproaches()

        await #expect(throws: outdated(frame, 1024, 768)) { try await call.value }
        #expect(watched.machine.performed == [.buttonDown(.left, at: point)])
        await watched.runner.callerEnded(.agent)
        #expect(watched.machine.performed == [.buttonDown(.left, at: point), .buttonUp(.left, at: point)])
        await watched.end()
    }

    @Test func aPersonsFrameOfAnotherEpochIsRefused() async throws {
        let watched = try await watchedMachine()
        let shown = try await watched.runner.displayState().frame
        let old = FrameID(epoch: shown.epoch.next(), number: shown.number)

        await #expect(throws: outdated(old, 800, 600)) {
            try await watched.runner.perform([Self.framedClick], by: .agent, origin: .person, frame: old)
        }
        #expect(watched.machine.performed.isEmpty)
        await watched.end()
    }

    @Test func aSmallerDisplayRefusesTheFrameRatherThanThePoint() async throws {
        let watched = try await watchedMachine()
        let frame = try await watched.runner.displayState().frame
        watched.machine.endResize(width: 640, height: 480)

        await #expect(throws: outdated(frame, 640, 480)) {
            try await watched.runner.perform([Self.framedClick], by: .agent, origin: .agent, frame: frame)
        }
        await watched.end()
    }

    @Test func aPauseAndResumeKeepTheEpoch() async throws {
        let watched = try await watchedMachine()
        let frame = try await watched.runner.displayState().frame

        try await watched.runner.pause()
        try await watched.runner.resume()
        try await watched.runner.perform([Self.framedClick], by: .agent, origin: .agent, frame: frame)

        #expect(watched.machine.performed == [Self.framedClick])
        await watched.end()
    }

    // The person's input names no frame, and nor does the release of what a caller held.
    @Test func theWindowAndACallersReleaseNameNoFrame() async throws {
        let watched = try await watchedMachine()
        let frame = try await watched.runner.displayState().frame
        let caller = InputCaller.client(UUID())

        try await watched.runner.perform([.keyDown(.shift)], by: caller, origin: .person, frame: frame)
        await watched.runner.callerEnded(caller)
        watched.machine.windowInput(.move(to: DisplayPoint(x: 5, y: 5)))
        try await eventually { watched.machine.performed.count == 3 }

        #expect(watched.machine.performedFrames == [frame, nil, nil])
        await watched.end()
    }

    // The silence watch takes a frame of another epoch as the screen moving, though its number is the same.
    @Test func anotherEpochMakesNoGuestUnresponsive() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (_, machine, run, coordinator) = try await runningMachine(spec)
        try await eventually { machine.guest.answered.contains("session/state") }

        machine.startsAnEpochAtEachRead = true
        machine.refuseGuestAgentConnections(.max)
        machine.guest.disconnect()
        try await eventually { coordinator.events.contains(.agentLost) }
        try await Task.sleep(for: .milliseconds(600))
        #expect(!coordinator.events.contains(.guestUnresponsive))

        machine.startsAnEpochAtEachRead = false
        try await eventually { coordinator.events.contains(.guestUnresponsive) }
        machine.refuseGuestAgentConnections(0)
        machine.finish(with: .stopped)
        await run.value
    }
}
