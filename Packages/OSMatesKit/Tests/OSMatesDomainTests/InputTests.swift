import Foundation
import OSMatesDomain
import Testing

@Suite struct KeystrokeTests {
    @Test(arguments: [
        ("return", Keystroke(.return)),
        ("shift+a", Keystroke(.a, modifiers: [.shift])),
        ("Ctrl+Alt+Delete", Keystroke(.delete, modifiers: [.control, .option])),
        ("cmd+q", Keystroke(.q, modifiers: [.command])),
        ("command+shift+4", Keystroke(.digit4, modifiers: [.command, .shift])),
        ("esc", Keystroke(.escape)),
        ("page-down", Keystroke(.pageDown)),
        ("f12", Keystroke(.f12)),
        ("f13", Keystroke(.f13)),
    ])
    func parsesKeyCombinations(text: String, expected: Keystroke) {
        #expect(Keystroke(text) == expected)
    }

    // The spellings of xdotool and the computer-use tools of Anthropic, OpenAI and Google.
    @Test(arguments: [
        ("Return", Keystroke(.return)), ("ENTER", Keystroke(.return)), ("BackSpace", Keystroke(.delete)),
        ("Page_Up", Keystroke(.pageUp)), ("PAGEDOWN", Keystroke(.pageDown)), ("ARROWLEFT", Keystroke(.left)),
        ("CTRL+ENTER", Keystroke(.return, modifiers: [.control])), ("super+l", Keystroke(.l, modifiers: [.command])),
        ("META+c", Keystroke(.c, modifiers: [.command])), ("alt+Tab", Keystroke(.tab, modifiers: [.option])),
        ("ctrl+shift+Escape", Keystroke(.escape, modifiers: [.control, .shift])), ("KP_Enter", Keystroke(.keypadEnter)),
        ("Super_L", Keystroke(.command)), ("Control_R", Keystroke(.rightControl)), ("win", Keystroke(.command)),
        ("Print", Keystroke(.printScreen)), ("Insert", Keystroke(.insert)),
        ("control+c", Keystroke(.c, modifiers: [.control])),
    ])
    func acceptsTheSpellingsOfComputerUseTools(text: String, expected: Keystroke) {
        #expect(Keystroke(text) == expected)
    }

    @Test func takesKeysPressedTogether() {
        #expect(Keystroke(keys: ["CTRL", "C"]) == Keystroke(.c, modifiers: [.control]))
        #expect(Keystroke(keys: ["c", "shift", "cmd"]) == Keystroke(.c, modifiers: [.shift, .command]))
        #expect(Keystroke(keys: ["shift"]) == Keystroke(.shift))
        #expect(Keystroke(keys: ["a", "b"]) == nil)
        #expect(Keystroke(keys: ["ctrl", "ctrl"]) == nil)
        #expect(Keystroke(keys: []) == nil)
    }

    @Test(arguments: ["", "shift+", "hyper+a", "shift+shift", "a+b", "f25"])
    func rejectsUnknownCombinations(text: String) {
        #expect(Keystroke(text) == nil)
    }

    @Test func describesModifiersInAFixedOrder() {
        #expect(Keystroke(.a, modifiers: [.command, .shift]).description == "shift+command+a")
    }
}

@Suite struct USKeyboardLayoutTests {
    @Test func typesLettersDigitsAndShiftedSymbols() throws {
        let keystrokes = try USKeyboardLayout.keystrokes(typing: "Ab1!\n")

        #expect(
            keystrokes == [
                Keystroke(.a, modifiers: [.shift]), Keystroke(.b), Keystroke(.digit1),
                Keystroke(.digit1, modifiers: [.shift]), Keystroke(.return),
            ])
    }

    @Test func typesEveryPrintableASCIICharacter() throws {
        let printable = (32...126).map { String(UnicodeScalar(UInt8($0))) }.joined()

        #expect(try USKeyboardLayout.keystrokes(typing: printable).count == printable.count)
        #expect(USKeyboardLayout.canType(printable))
    }

    @Test func rejectsCharactersWithoutAKey() {
        #expect(throws: InputError.unsupportedCharacter("é")) { try USKeyboardLayout.keystrokes(typing: "café") }
        #expect(!USKeyboardLayout.canType("café"))
    }
}

@Suite struct InputActionTests {

    @Test func acceptsPointsOnTheDisplay() throws {
        try InputAction.click(at: DisplayPoint(x: 1023, y: 767), button: .right, count: 2, modifiers: [.shift])
            .validate(width: 1024, height: 768)
        try InputAction.drag(
            path: [DisplayPoint(x: 0, y: 0), DisplayPoint(x: 10, y: 10), DisplayPoint(x: 5, y: 700)], button: .left,
            modifiers: []
        ).validate(width: 1024, height: 768)
        try InputAction.scroll(at: DisplayPoint(x: 5, y: 5), deltaX: 0.5, deltaY: -2.25, modifiers: [.control])
            .validate(width: 1024, height: 768)
    }

    @Test func rejectsPointsOutsideTheDisplay() {
        let point = DisplayPoint(x: 1024, y: 10)
        #expect(throws: InputError.pointOutsideDisplay(point, width: 1024, height: 768)) {
            try InputAction.move(to: point).validate(width: 1024, height: 768)
        }
        #expect(throws: InputError.self) {
            try InputAction.drag(path: [DisplayPoint(x: 0, y: 0), point], button: .left, modifiers: [])
                .validate(width: 1024, height: 768)
        }
    }

    @Test func rejectsUnsupportedClickCountsShortDragsAndHugeScrolls() {
        #expect(throws: InputError.unsupportedClickCount(4)) {
            try InputAction.click(at: DisplayPoint(x: 1, y: 1), button: .left, count: 4, modifiers: [])
                .validate(width: 1024, height: 768)
        }
        #expect(throws: InputError.shortDragPath) {
            try InputAction.drag(path: [DisplayPoint(x: 1, y: 1)], button: .left, modifiers: []).validate(
                width: 1024, height: 768)
        }
        #expect(throws: InputError.invalidScroll) {
            try InputAction.scroll(at: DisplayPoint(x: 1, y: 1), deltaX: 0, deltaY: .infinity, modifiers: [])
                .validate(width: 1024, height: 768)
        }
    }

    @Test func shapeChecksNeedNoDisplay() throws {
        try InputAction.move(to: DisplayPoint(x: 5000, y: 5000)).validate()
        #expect(throws: InputError.unsupportedClickCount(4)) {
            try InputAction.click(at: DisplayPoint(x: 1, y: 1), button: .left, count: 4, modifiers: []).validate()
        }
        #expect(throws: InputError.shortDragPath) {
            try InputAction.drag(path: [DisplayPoint(x: 1, y: 1)], button: .left, modifiers: []).validate()
        }
    }

    // The worker checks points against what the display shows, which a resize changes (ADR-0044).
    @Test func boundsChecksUseTheGivenSize() throws {
        let point = DisplayPoint(x: 1500, y: 900)
        try InputAction.move(to: point).validate(width: 1600, height: 1000)
        #expect(throws: InputError.pointOutsideDisplay(point, width: 1280, height: 800)) {
            try InputAction.move(to: point).validate(width: 1280, height: 800)
        }
    }

    @Test func rejectsTextThatCannotBeTypedButPastesIt() throws {
        #expect(throws: InputError.self) { try InputAction.type("naïve").validate(width: 1024, height: 768) }
        try InputAction.paste("naïve").validate(width: 1024, height: 768)
        #expect(throws: InputError.unpastableText) { try InputAction.paste("").validate(width: 1024, height: 768) }
    }
}
