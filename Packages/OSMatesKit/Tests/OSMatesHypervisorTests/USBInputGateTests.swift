import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// A view's input on the engine: each report that presses, moves or scrolls is queued only inside the view's gate,
// releases go unchecked, and a refused step lets go of what the item pressed (ADR-0174 point 12).
@Suite(.timeLimit(.minutes(1))) struct USBInputGateTests {
    let input = USBInputTests.patient()
    let point = DisplayPoint(x: 5, y: 5)

    init() {
        USBInputTests.configure(input, armed: false)
    }

    @Test func aClosedGateQueuesNoPressMoveOrScrollAndAReleaseStillGoes() async throws {
        let gate = ViewInputGate()
        let deadline = gate.deadline(after: gate.mark)
        gate.close()

        for action: InputAction in [
            .buttonDown(.left, at: point), .move(to: point), .keyDown(.a),
            .scroll(at: point, deltaX: 0, deltaY: 1, modifiers: []),
        ] {
            await #expect(throws: InputError.inputExpired, "\(action)") {
                try await input.perform([action], width: 800, height: 600, deadline: deadline)
            }
        }
        #expect(input.tablet.backlog.waiting == 0 && input.keyboard.backlog.waiting == 0)

        try await input.perform([.buttonUp(.left, at: point)], width: 800, height: 600, deadline: deadline)
        #expect(input.tablet.backlog.waiting + input.tablet.backlog.taken == 1, "the release went")
    }

    @Test func anItemPastItsDeadlineLeavesNothingDown() async throws {
        let gate = ViewInputGate(opened: .now - .seconds(20))
        let deadline = gate.deadline(after: 0)

        await #expect(throws: InputError.inputExpired) {
            try await input.perform(
                [.keystrokes([KeystrokeRun(modifiers: [.shift], keys: [.a])])], width: 800, height: 600,
                deadline: deadline)
        }

        #expect(input.keyboard.currentReport.allSatisfy { $0 == 0 })
        #expect(input.keyboard.backlog.waiting == 0)
    }

    // The view's time stands still, so a loaded Mac's slow turns do not run out the item's 10 seconds.
    @Test func anOpenGateDeliversWithinTheDeadline() async throws {
        let opened = ContinuousClock.now
        let gate = ViewInputGate(opened: opened, now: { opened })
        try await input.perform(
            [.move(to: point), .buttonDown(.left, at: point)], width: 800, height: 600,
            deadline: gate.deadline(after: gate.mark))
        #expect(input.tablet.backlog.waiting + input.tablet.backlog.taken == 2)
    }
}
