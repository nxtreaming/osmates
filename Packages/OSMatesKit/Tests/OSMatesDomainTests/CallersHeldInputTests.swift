import Foundation
import OSMatesDomain
import Testing

// Which callers hold each key and button the guest has down (ADR-0074).
@Suite struct CallersHeldInputTests {
    let first = InputCaller.client(UUID())
    let second = InputCaller.client(UUID())
    let point = DisplayPoint(x: 10, y: 20)

    @Test func endsOnlyWhatTheCallerAloneHeld() {
        var book = CallersHeldInput()
        book.note(.keyDown(.shift), by: first)
        book.note(.buttonDown(.left, at: point), by: first)
        book.note(.keyDown(.shift), by: second)

        #expect(book.end(first) == HeldInput(buttons: [.left]))
        #expect(book.end(second) == HeldInput(keys: [.shift]))
        #expect(book.isEmpty)
    }

    // The guest has one Control, so any caller's release lifts it for all.
    @Test func aKeyUpFromAnyCallerLiftsTheKey() {
        var book = CallersHeldInput()
        book.note(.keyDown(.control), by: first)
        book.note(.keyUp(.control), by: second)
        book.note(.buttonDown(.right, at: point), by: first)
        book.note(.buttonUp(.right, at: point), by: .window)

        #expect(book.end(first).isEmpty)
        #expect(book.isEmpty)
    }

    // Keys most recent first, so that a key goes up before the modifiers held with it; then buttons.
    @Test func endAllKeepsThePersonsToTheWindow() {
        var book = CallersHeldInput()
        book.note(.keyDown(.command), by: .window)
        book.note(.keyDown(.shift), by: .window)
        book.note(.keyDown(.option), by: first)
        book.note(.buttonDown(.left, at: point), by: .osmatesd)
        book.note(.keyDown(.shift), by: first)

        #expect(book.endAll() == HeldInput(keys: [.option, .shift], buttons: [.left]))
        #expect(!book.isEmpty, "the window's Command stays for capture's end")
        #expect(book.end(first).isEmpty)
        #expect(book.end(.window) == HeldInput(keys: [.command]))
        #expect(book.isEmpty)
    }

    @Test func onlyKeysAndButtonsDownLeaveInputDown() {
        let leaving: [InputAction] = [.keyDown(.a), .buttonDown(.left, at: point)]
        let others: [InputAction] = [
            .keyUp(.a), .press(Keystroke(.a)), .type("a"), .paste("a"), .move(to: point),
            .click(at: point, button: .left, count: 1, modifiers: []), .buttonUp(.left, at: point),
            .drag(path: [point, point], button: .left, modifiers: []),
            .scroll(at: point, deltaX: 0, deltaY: 1, modifiers: []),
        ]

        #expect(leaving.map(\.leavesInputDown) == [true, true])
        #expect(others.filter(\.leavesInputDown) == [])
    }
}
