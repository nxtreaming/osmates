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

    // W3C UI Events codes, with and without hyphens, xdotool's keysyms and the Japanese and Korean names.
    @Test(arguments: [
        ("intl-backslash", Key.intlBackslash), ("IntlBackslash", .intlBackslash), ("NonUSBackslash", .intlBackslash),
        ("102nd", .intlBackslash), ("intl-ro", .intlRo), ("IntlRo", .intlRo), ("ro", .intlRo), ("intl-yen", .intlYen),
        ("IntlYen", .intlYen), ("yen", .intlYen), ("keypad-comma", .keypadComma), ("NumpadComma", .keypadComma),
        ("KP_Comma", .keypadComma), ("lang1", .lang1), ("Lang1", .lang1), ("ImeOn", .lang1), ("Hangul", .lang1),
        ("Hangul_Mode", .lang1), ("lang2", .lang2), ("Eisu", .lang2), ("Eisu_toggle", .lang2), ("ImeOff", .lang2),
        ("Hanja", .lang2), ("kana-mode", .kanaMode), ("KanaMode", .kanaMode), ("Hiragana_Katakana", .kanaMode),
        ("Katakana_Hiragana", .kanaMode), ("convert", .convert), ("Henkan", .convert), ("Henkan_Mode", .convert),
        ("non-convert", .nonConvert), ("NonConvert", .nonConvert), ("Muhenkan", .nonConvert),
        ("Zenkaku_Hankaku", .grave),
    ])
    func namesTheISOAndJISKeys(name: String, key: Key) {
        #expect(Key(name: name) == key)
    }

    // かな is lang1 on a Mac's keyboard and kana-mode on a PC's, so the name alone says neither.
    @Test func kanaIsNotAKey() {
        #expect(Key(name: "kana") == nil)
    }

    @Test func keystrokesTakeTheNewKeys() {
        #expect(Keystroke("ctrl+eisu") == Keystroke(.lang2, modifiers: [.control]))
        #expect(Keystroke("shift+intl-ro") == Keystroke(.intlRo, modifiers: [.shift]))
        #expect(Keystroke(keys: ["ALT", "Lang1"]) == Keystroke(.lang1, modifiers: [.option]))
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

    // The guest's layout decides what types; only control characters other than Return and Tab are refused here
    // (ADR-0115).
    @Test func acceptsAnyTextWithoutControlCharacters() throws {
        try InputAction.type("naïve é\n\t").validate(width: 1024, height: 768)
        #expect(throws: InputError.unsupportedCharacter("\u{7}")) {
            try InputAction.type("bell\u{7}").validate(width: 1024, height: 768)
        }
        #expect(throws: InputError.self) { try InputAction.type("\r").validate() }
        try InputAction.paste("naïve").validate(width: 1024, height: 768)
        #expect(throws: InputError.unpastableText) { try InputAction.paste("").validate(width: 1024, height: 768) }
    }

    // Only modifier keys are held, and a run holds keys of its own.
    @Test func keystrokesHoldModifiersAroundOtherKeys() throws {
        try InputAction.keystrokes([KeystrokeRun(modifiers: [.control, .rightOption], keys: [.digit0])]).validate()
        #expect(throws: InputError.invalidKeystrokes) {
            try InputAction.keystrokes([KeystrokeRun(modifiers: [.a], keys: [.b])]).validate()
        }
        #expect(throws: InputError.invalidKeystrokes) {
            try InputAction.keystrokes([KeystrokeRun(modifiers: [.shift], keys: [.control])]).validate()
        }
        #expect(throws: InputError.invalidKeystrokes) {
            try InputAction.keystrokes([KeystrokeRun(keys: [])]).validate()
        }
        #expect(InputAction.keystrokes([KeystrokeRun(modifiers: [.shift], keys: [.a])]).keys == [.shift, .a])
    }
}

// Pointer actions keep to the epoch of the frame their points come from; keys and text go at any size (ADR-0108).
@Suite struct InputFrameTests {
    static let epoch = DisplayEpoch(rawValue: 0x5e0c_9b21)
    static let shown = DisplayState(frame: FrameID(epoch: epoch, number: 40), width: 1280, height: 800)
    static let point = DisplayPoint(x: 10, y: 20)
    static let pointer: [InputAction] = [
        .move(to: point), .click(at: point, button: .left, count: 1, modifiers: []),
        .drag(path: [point, DisplayPoint(x: 30, y: 40)], button: .left, modifiers: []),
        .scroll(at: point, deltaX: 0, deltaY: 1, modifiers: []), .buttonDown(.left, at: point),
        .buttonUp(.left, at: point),
    ]
    static let keys: [InputAction] = [.press(Keystroke(.a)), .keyDown(.shift), .keyUp(.shift), .type("x"), .paste("y")]

    @Test func aPointerActionKeepsToItsFramesEpoch() throws {
        let old = FrameID(epoch: Self.epoch.next(), number: 99)
        for action in Self.pointer {
            try InputAction.check([action], against: nil, shown: Self.shown)
            try InputAction.check([action], against: FrameID(epoch: Self.epoch, number: 1), shown: Self.shown)
            try InputAction.check([action], against: FrameID(epoch: Self.epoch, number: 900), shown: Self.shown)
            #expect(throws: InputError.frameOutdated(old, width: 1280, height: 800, isResizing: false)) {
                try InputAction.check(Self.keys + [action], against: old, shown: Self.shown)
            }
        }
        try InputAction.check(Self.keys, against: old, shown: Self.shown)
    }

    @Test func noFramePassesWhileTheDisplayResizes() throws {
        var resizing = Self.shown
        resizing.isResizing = true
        let frame = FrameID(epoch: Self.epoch, number: 40)
        #expect(throws: InputError.frameOutdated(frame, width: 1280, height: 800, isResizing: true)) {
            try InputAction.check([.move(to: Self.point)], against: frame, shown: resizing)
        }
        try InputAction.check(Self.keys, against: frame, shown: resizing)
        try InputAction.check([.move(to: Self.point)], against: nil, shown: resizing)
    }
}

@Suite struct HeldInputTests {
    static let point = DisplayPoint(x: 10, y: 20)

    @Test func keepsWhatGoesDownUntilItComesUp() {
        var held = HeldInput()
        for action: InputAction in [
            .keyDown(.shift), .keyDown(.a), .buttonDown(.left, at: Self.point), .buttonDown(.right, at: Self.point),
            .keyDown(.b), .keyUp(.b), .buttonUp(.right, at: Self.point), .keyDown(.shift),
        ] {
            held.note(action)
        }

        #expect(held == HeldInput(keys: [.a, .shift], buttons: [.left]), "the last pressed goes up first")
        #expect(held.releases(at: Self.point) == [.keyUp(.a), .keyUp(.shift), .buttonUp(.left, at: Self.point)])
    }

    @Test func otherActionsLetGoOfWhatTheyPress() {
        var held = HeldInput()
        for action: InputAction in [
            .press(Keystroke(.c, modifiers: [.command])), .type("Hi"), .paste("x"), .move(to: Self.point),
            .click(at: Self.point, button: .left, count: 2, modifiers: [.shift]),
            .drag(path: [Self.point, Self.point], button: .left, modifiers: [.option]),
            .scroll(at: Self.point, deltaX: 0, deltaY: 1, modifiers: [.control]),
        ] {
            held.note(action)
        }

        #expect(held.isEmpty)
        #expect(held.releases(at: Self.point).isEmpty)
    }
}

// The keyboard's pace: the runs text becomes, the time a request types for and its bound (ADR-0066).
@Suite struct TypingTests {
    // Every other character shifted, the most key changes 1000 printable characters make.
    static let worst = String(repeating: "Aa", count: 500)
    static let point = DisplayPoint(x: 10, y: 20)

    @Test func typingHoldsShiftAcrossARun() throws {
        #expect(
            try USKeyboardLayout.runs(typing: "aBC!d") == [
                KeystrokeRun(keys: [.a]), KeystrokeRun(modifiers: [.shift], keys: [.b, .c, .digit1]),
                KeystrokeRun(keys: [.d]),
            ])
    }

    @Test func typingDurationCountsEveryKeyChange() {
        let interval = InputAction.keyInterval
        #expect(InputAction.typingDuration(of: [.type("aBC!d")]) == interval * 12)
        #expect(InputAction.typingDuration(of: [.keyDown(.a), .keyUp(.a)]) == interval * 2)
        #expect(InputAction.typingDuration(of: [.press(Keystroke(.c, modifiers: [.control]))]) == interval * 4)
        #expect(
            InputAction.typingDuration(of: [.click(at: Self.point, button: .left, count: 2, modifiers: [.command])])
                == interval * 2)
        #expect(
            InputAction.typingDuration(of: [
                .move(to: Self.point), .drag(path: [Self.point, Self.point], button: .left, modifiers: []),
                .scroll(at: Self.point, deltaX: 0, deltaY: 1, modifiers: [.shift, .option]),
                .buttonDown(.left, at: Self.point), .buttonUp(.left, at: Self.point),
            ]) == interval * 4)
        #expect(InputAction.typingDuration(of: [.paste("Xin chào")]) == interval * 4)
        // US runs for what US types, and 6 changes for another character, which the worker checks again.
        #expect(InputAction.typingDuration(of: [.type("naïve")]) == interval * (2 * 4 + 6))
        #expect(InputAction.estimatedKeyChanges(typing: "é") == 6)
        #expect(InputAction.estimatedKeyChanges(typing: "aBC!d") == 12)
        #expect(
            InputAction.typingDuration(of: [
                .keystrokes([KeystrokeRun(modifiers: [.control, .rightOption], keys: [.e])])
            ])
                == interval * 6)
    }

    // Text on a Windows guest's layout counts the most a request types once, whatever the estimate, and the wait for
    // the layout (ADR-0115).
    @Test func theAnswerBoundCountsTheGuestsLayoutOnce() {
        let two: [InputAction] = [.type("hello"), .press(Keystroke(.return)), .type("world")]
        let us = InputAction.answerBound(two)
        let guest = InputAction.answerBound(two, typesOnGuestLayout: true)
        let others = InputAction.keyboardBudget(of: [.press(Keystroke(.return))])
        #expect(
            guest == .seconds(30) + others + .milliseconds(37_500) + InputAction.signInLayoutWait + .seconds(3))
        #expect(guest > us)
        #expect(
            InputAction.answerBound([.press(Keystroke(.a))], typesOnGuestLayout: true)
                == InputAction.answerBound([.press(Keystroke(.a))]))
        #expect(InputAction.needsGuestLayout([.press(Keystroke(.a, modifiers: [.control]))]))
        #expect(!InputAction.needsGuestLayout([.press(Keystroke(.a)), .press(Keystroke(.f4, modifiers: [.option]))]))
        // Command held by an earlier key down of the request, or by the caller, counts for a pressed letter.
        #expect(InputAction.needsGuestLayout([.keyDown(.command), .press(Keystroke(.v))]))
        #expect(!InputAction.needsGuestLayout([.keyDown(.command), .keyUp(.command), .press(Keystroke(.v))]))
        #expect(InputAction.needsGuestLayout([.press(Keystroke(.v))], holding: [.command]))
        #expect(!InputAction.needsGuestLayout([.press(Keystroke(.v))], holding: [.shift]))
    }

    @Test func aRequestTypesForAtMostThirtySeconds() throws {
        try InputAction.validateTyping([.type(Self.worst)])
        #expect(throws: InputError.typingTooLong(.milliseconds(30_010))) {
            try InputAction.validateTyping([.type(Self.worst), .keyDown(.a)])
        }
        let message = InputError.typingTooLong(.milliseconds(30_010)).description
        #expect(message.hasPrefix("Typing this takes 30.01 s at the keyboard's pace, more than the 30 s"), "\(message)")
        #expect(message.contains("Paste it") && message.contains("type it in parts with keys"), "\(message)")
    }

    @Test func theKeyboardBudgetIsFiveQuartersAndTwoSeconds() {
        #expect(InputAction.keyboardBudget(of: [.type(Self.worst)]) == .milliseconds(39_500))
        #expect(InputAction.keyboardBudget(of: [.move(to: Self.point)]) == .seconds(2))
    }

    @Test func typingPartsStayWithinTheBound() throws {
        let printable = (0x20...0x7E).map { Character(UnicodeScalar(UInt8($0))) }
        let text = String((0..<5000).map { printable[$0 * 37 % printable.count] })

        let parts = InputAction.typingParts(of: text)

        #expect(parts.count > 1 && parts.joined() == text)
        for part in parts {
            #expect(InputAction.typingDuration(of: [.type(part)]) <= InputAction.maximumTypingDuration)
        }
        for (part, next) in zip(parts, parts.dropFirst()) {
            let longer = part + String(next.prefix(1))
            #expect(InputAction.typingDuration(of: [.type(longer)]) > InputAction.maximumTypingDuration)
        }
        #expect(InputAction.typingParts(of: "").isEmpty)
        // A part that starts within a run presses Shift again: 2 + 2 * 1499 changes, then 2 + 2 * 101.
        #expect(InputAction.typingParts(of: String(repeating: "A", count: 1600)).map(\.count) == [1499, 101])
        // 6 changes for each character US lacks.
        #expect(InputAction.typingParts(of: String(repeating: "é", count: 600)).map(\.count) == [500, 100])
        #expect(InputAction.halves(of: "abcde") == ["ab", "cde"] && InputAction.halves(of: "a") == ["a"])
    }

    // What the guest's layout cannot type comes back refused, and the caller pastes it (ADR-0115).
    @Test func autoTypesWhatFitsAndPastesTheRest() {
        let enter = InputAction.press(Keystroke(.return))
        #expect(InputAction.typedOrPasted("Xin chào") == .type("Xin chào"))
        #expect(InputAction.typedOrPasted(Self.worst) == .type(Self.worst))
        let longer = String(repeating: Self.worst, count: 3)
        #expect(InputAction.typedOrPasted(longer) == .paste(longer))
        #expect(InputAction.typedOrPasted(Self.worst, then: [enter]) == .paste(Self.worst))
        #expect(InputAction.typedOrPasted("hello", then: [enter]) == .type("hello"))
    }

    // A call that moves the pointer keeps 3 of its 30 seconds for the agent's pointer (ADR-0085).
    @Test func aCallWithAPointerActionCountsTheApproachBudget() throws {
        let click = InputAction.click(at: Self.point, button: .left, count: 1, modifiers: [])
        // A lowercase letter is two key changes, 20 ms.
        func typing(_ milliseconds: Int) -> InputAction { .type(String(repeating: "a", count: milliseconds / 20)) }

        try InputAction.validateTyping([.type(Self.worst)])
        try InputAction.validateTyping([typing(27_000), click])
        try InputAction.validateTyping([typing(26_000), click])
        let error = InputError.callTooLong(typing: .seconds(28), approach: .seconds(3))
        #expect(throws: error) { try InputAction.validateTyping([typing(28_000), click]) }
        #expect(
            error.description
                == "Typing this takes 28 s at the keyboard's pace, and the agent's pointer may take 3 s more to reach "
                + "its targets: more than the 30 s a call may take. Send the pointer actions in a call of their own, "
                + "or paste the text.")

        let text = String(repeating: "a", count: 1375)
        #expect(InputAction.typedOrPasted(text) == .type(text))
        #expect(InputAction.typedOrPasted(text, then: [click]) == .paste(text))

        #expect(InputAction.approach(of: [.press(Keystroke(.return)), .type("a")]) == .zero)
        #expect(InputAction.approach(of: [.type("a"), .move(to: Self.point)]) == InputAction.approachBudget)
        // 30 s, a keyboard budget of 2 s, a second for the action and the approach.
        #expect(InputAction.answerBound([click]) == .seconds(36))
        #expect(InputAction.answerBound([.keyDown(.a)]) == .seconds(33) + .microseconds(12_500))
    }

    // The counted part of typing 20 characters in under 0.7 s, which pins it against a later change of the pace.
    @Test func aTwentyCharacterTextTypesInUnderSevenTenthsOfASecond() {
        for text in ["Hello, World 2026-10", "IeuS3Tk02ZY6BWzhlsoE"] {
            #expect(text.count == 20)
            #expect(InputAction.typingDuration(of: [.type(text)]) <= .milliseconds(600), "\(text)")
        }
    }

    @Test func aThousandCharactersFitOneRequest() throws {
        #expect(InputAction.typingDuration(of: [.type(Self.worst)]) == InputAction.maximumTypingDuration)
        #expect(throws: InputError.self) { try InputAction.validateTyping([.type(Self.worst + "A")]) }
    }

    // One wheel report a notch of a scroll's larger axis, rounded up, a key interval each (ADR-0113).
    @Test func theAnswerBoundCountsWheelReports() {
        let click = InputAction.click(at: Self.point, button: .left, count: 1, modifiers: [])
        func scroll(_ x: Double, _ y: Double) -> InputAction {
            .scroll(at: Self.point, deltaX: x, deltaY: y, modifiers: [])
        }
        #expect(InputAction.answerBound([scroll(0, 1000)]) == InputAction.answerBound([click]) + .seconds(10))
        #expect(InputAction.wheelReports(of: [scroll(0.5, 2.5)]) == 3)
        #expect(InputAction.answerBound([scroll(0.5, 2.5)]) == InputAction.answerBound([click]) + .milliseconds(30))
        #expect(InputAction.wheelReports(of: [scroll(-4, 1), click, scroll(0, -0.01)]) == 5)
        #expect(InputAction.wheelReports(of: [click, .type("a")]) == 0)
    }

    // The 30 s count key changes only, as a drag's moves are not counted.
    @Test func validateTypingIgnoresWheelReports() throws {
        let scroll = InputAction.scroll(at: Self.point, deltaX: 0, deltaY: 1000, modifiers: [])
        try InputAction.validateTyping([scroll, scroll, scroll, .type(String(repeating: "a", count: 1300))])
        #expect(InputAction.typingDuration(of: [scroll]) == .zero)
    }
}
