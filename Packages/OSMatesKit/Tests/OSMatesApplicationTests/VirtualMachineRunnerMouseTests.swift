import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The window's relative mouse and pinch in the input turn (ADR-0113).
extension VirtualMachineRunnerDisplayTests {
    static let point = DisplayPoint(x: 10, y: 10)

    // What waits while a paste holds the input turn, once `arrived` says the last input reached it, then what the
    // machine got once it let go.
    func waitingThenSent(_ inputs: [WindowInput], arrived: ([WindowInput]) -> Bool) async throws
        -> (waiting: [WindowInput], sent: [WindowInput])
    {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        let (paste, release) = await pasteHoldingTheInputTurn(of: runner)
        for input in inputs {
            machine.windowInput(input)
        }
        try await eventually { arrived(await runner.windowInputs) }
        let waiting = await runner.windowInputs
        release.finish()
        await paste.value
        let sent = {
            machine.performedWindowPointers.map(WindowInput.pointer) + machine.performed.map(WindowInput.action)
        }
        try await eventually { await runner.windowInputs.isEmpty && sent().count == waiting.count }
        try await stop(run)
        return (waiting, sent())
    }

    @Test func mouseReportsWithTheSameButtonsMerge() async throws {
        let reports = [
            MouseReport(deltaX: 3, deltaY: -1), MouseReport(deltaX: 4, deltaY: 2, wheelY: 1.0 / 120),
            MouseReport(deltaX: -2, wheelX: 0.5),
        ]

        let merged = WindowInput.pointer(.mouse(MouseReport(deltaX: 5, deltaY: 1, wheelX: 0.5, wheelY: 1.0 / 120)))

        let (waiting, sent) = try await waitingThenSent(reports.map { .pointer(.mouse($0)) }) { $0 == [merged] }

        #expect(waiting == [merged] && sent == [merged])
    }

    @Test func aButtonChangeKeepsItsPlace() async throws {
        let reports = [
            MouseReport(deltaX: 3), MouseReport(deltaX: 1, buttons: [.left]), MouseReport(deltaX: 2, buttons: [.left]),
            MouseReport(buttons: []),
        ]

        let expected = [
            MouseReport(deltaX: 3), MouseReport(deltaX: 3, buttons: [.left]), MouseReport(buttons: []),
        ].map { WindowInput.pointer(.mouse($0)) }

        let (waiting, _) = try await waitingThenSent(reports.map { .pointer(.mouse($0)) }) { $0 == expected }

        #expect(waiting == expected)
    }

    // One scroll waiting, by how much.
    static func scrolled(_ waiting: [WindowInput]) -> Double? {
        guard case .action(.scroll(_, _, let deltaY, _)) = waiting.first, waiting.count == 1 else { return nil }
        return deltaY
    }

    @Test func scrollPartsSumWhileTheTurnIsBusy() async throws {
        let parts = (0..<3).map { _ in
            WindowInput.action(.scroll(at: Self.point, deltaX: 0, deltaY: 1.0 / 120, modifiers: []))
        }

        let (waiting, sent) = try await waitingThenSent(parts) { waiting in
            Self.scrolled(waiting).map { abs($0 - 3.0 / 120) < 1e-12 } ?? false
        }

        guard let deltaY = Self.scrolled(waiting), sent.count == 1 else {
            Issue.record("\(waiting)")
            return
        }
        #expect(abs(deltaY - 3.0 / 120) < 1e-12, "no part is lost")
    }

    @Test func zoomStepsMergeAndKeepTheirEnd() async throws {
        let steps: [WindowPointer] = [
            .zoom(at: Self.point, notches: -1, ends: false), .zoom(at: Self.point, notches: -1, ends: false),
            .zoom(at: Self.point, notches: 0, ends: true), .zoom(at: Self.point, notches: 1, ends: false),
        ]

        let expected: [WindowPointer] = [
            .zoom(at: Self.point, notches: -2, ends: true), .zoom(at: Self.point, notches: 1, ends: false),
        ]

        let (waiting, _) = try await waitingThenSent(steps.map(WindowInput.pointer)) {
            $0 == expected.map(WindowInput.pointer)
        }

        #expect(waiting == expected.map(WindowInput.pointer), "a pinch's end starts the next one")
    }

    @Test func windowActionsKeepTheirOrderWithMouseReports() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        let order = EventOrder()
        machine.record(into: order)

        machine.windowInput(.keyDown(.shift))
        machine.windowInput(.mouse(MouseReport(buttons: [.left])))
        machine.windowInput(.keyUp(.shift))
        machine.windowInput(.zoom(at: Self.point, notches: -1, ends: true))
        try await eventually { order.all.count == 4 }

        #expect(order.all == ["perform keyDown", "perform mouse", "perform keyUp", "perform zoom"])
        _ = runner
        try await stop(run)
    }

    // The tablet's point is unknown once the mouse moved the guest's pointer, so a resize places nothing.
    @Test func mouseMotionForgetsThePointerSoAResizePutsNothingBack() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        machine.windowInput(.move(to: DisplayPoint(x: 1800, y: 1100)))
        machine.windowInput(.mouse(MouseReport(deltaX: 5)))
        try await eventually { machine.performedWindowPointers.count == 1 }
        try await Task.sleep(for: .milliseconds(20))
        let performed = machine.performed

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))

        #expect(result.outcome == .shown)
        #expect(machine.performed == performed, "no move puts the pointer back")
        #expect(try await runner.displayState().pointer == nil)
        try await stop(run)
    }
}

extension VirtualMachineRunnerTests {
    // While paused only what lets go goes: a mouse report that lets buttons up without motion or wheel, and a pinch's
    // end without its notches (ADR-0113).
    @Test(.timeLimit(.minutes(1))) func aPauseDropsMotionAndKeepsReleases() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (_, machine, run, coordinator) = try await runningMachine(spec)
        let point = DisplayPoint(x: 10, y: 10)
        machine.windowInput(.mouse(MouseReport(buttons: [.left, .right])))
        try await eventually { machine.performedWindowPointers.count == 1 }
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }

        machine.windowInput(.mouse(MouseReport(deltaX: 4, buttons: [.left, .right])))
        machine.windowInput(.mouse(MouseReport(buttons: [.left, .right, .middle])))
        machine.windowInput(.mouse(MouseReport(wheelY: 1)))
        machine.windowInput(.mouse(MouseReport(buttons: [.right])))
        machine.windowInput(.zoom(at: point, notches: -1, ends: false))
        machine.windowInput(.zoom(at: point, notches: -1, ends: true))

        try await eventually { machine.performedWindowPointers.count == 3 }
        try await Task.sleep(for: .milliseconds(50))
        let expected: [WindowPointer] = [
            .mouse(MouseReport(buttons: [.left, .right])), .mouse(MouseReport(buttons: [.right])),
            .zoom(at: point, notches: 0, ends: true),
        ]
        #expect(machine.performedWindowPointers == expected)
        machine.finish(with: .stopped)
        await run.value
    }
}
