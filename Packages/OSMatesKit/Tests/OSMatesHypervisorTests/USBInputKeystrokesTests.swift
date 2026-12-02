import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// Text the worker mapped on the guest's layout is one action of runs, which the keyboard holds as it holds a US run's
// Shift: modifier keys down in order and up in reverse, none it did not press, and the ones it pressed up when the
// request fails (ADR-0115).
extension USBInputTests {
    static func report(_ modifiers: UInt8, _ key: Key? = nil) -> Data {
        USBInput.keyboardReport(modifiers: modifiers, keys: key.map { [KeyboardUsage.of($0)] } ?? [])
    }

    @Test(.timeLimit(.minutes(1))) func holdsAltGrAsLeftControlThenRightOption() async throws {
        let input = Self.patient(keyInterval: .milliseconds(1))
        Self.configure(input, armed: false)
        let guest = PollingGuest(input)
        defer { guest.finish() }
        let run = KeystrokeRun(modifiers: [.control, .rightOption], keys: [.digit0])

        try await input.perform([.keystrokes([run])], width: 800, height: 600)

        #expect(
            try await guest.reports(6) == [
                Self.report(0x01), Self.report(0x41), Self.report(0x41, .digit0), Self.report(0x41), Self.report(0x01),
                Self.report(0),
            ])
    }

    // Another caller's Shift is down: the run neither presses it again nor lets it up.
    @Test(.timeLimit(.minutes(1))) func leavesAShiftItDidNotPress() async throws {
        let input = Self.patient(keyInterval: .milliseconds(1))
        Self.configure(input, armed: false)
        let guest = PollingGuest(input)
        defer { guest.finish() }
        try await input.perform([.keyDown(.shift)], width: 800, height: 600)

        try await input.perform(
            [.keystrokes([KeystrokeRun(modifiers: [.shift], keys: [.a])])], width: 800, height: 600)

        #expect(try await guest.reports(3) == [Self.report(0x02), Self.report(0x02, .a), Self.report(0x02)])
        try await Task.sleep(for: .milliseconds(50))
        #expect(guest.taken.withLock { $0.count } == 3)
    }

    // The budget runs out with Shift down: the keyboard lets it up, and counts the run's keys as the request's presses.
    // The guest takes Shift's and A's reports and no more; the budget and the waits for the guest count on clocks only
    // the test moves, and it moves the budget's past its end while B waits for A's key up to be taken.
    @Test(.timeLimit(.minutes(1))) func aFailedRunLetsUpWhatItPressed() async throws {
        let budgetClock = ManualClock()
        let input = USBInput(keyInterval: .zero, clock: ManualClock(), budgetClock: budgetClock)
        Self.configure(input, armed: false)
        let actions = [InputAction.keystrokes([KeystrokeRun(modifiers: [.shift], keys: [.a, .b, .c])])]
        let typing = Task { try await input.perform(actions, width: 800, height: 600) }
        defer { typing.cancel() }

        var taken: [Data] = []
        while taken.count < 2 {
            try await eventually(every: .milliseconds(1)) { input.keyboard.backlog.waiting > 0 }
            if case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) {
                taken.append(report)
            }
        }
        try await eventually(every: .milliseconds(1)) { input.keyboard.backlog.waiting > 0 }
        try await Self.looksAgain(at: budgetClock)
        budgetClock.advance(by: InputAction.keyboardBudget(of: actions) + .milliseconds(1))

        await #expect(throws: InputError.keysTakenTooSlowly(pressed: 1, of: 3)) { try await Self.value(of: typing) }
        #expect(taken == [Self.report(0x02), Self.report(0x02, .a)])
        #expect(input.keyboard.currentReport == Self.report(0))
    }
}
