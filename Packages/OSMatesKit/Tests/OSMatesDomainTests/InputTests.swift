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
    ])
    func parsesKeyCombinations(text: String, expected: Keystroke) {
        #expect(Keystroke(text) == expected)
    }

    @Test(arguments: ["", "shift+", "hyper+a", "shift+shift", "a+b", "f13"])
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
    }

    @Test func rejectsCharactersWithoutAKey() {
        #expect(throws: InputError.unsupportedCharacter("é")) { try USKeyboardLayout.keystrokes(typing: "café") }
    }
}

@Suite struct InputActionTests {
    let display = DisplaySpec(width: 1024, height: 768)

    @Test func acceptsPointsOnTheDisplay() throws {
        try InputAction.click(at: DisplayPoint(x: 1023, y: 767), button: .right, count: 2).validate(on: display)
        try InputAction.drag(from: DisplayPoint(x: 0, y: 0), to: DisplayPoint(x: 10, y: 10), button: .left)
            .validate(on: display)
    }

    @Test func rejectsPointsOutsideTheDisplay() {
        let point = DisplayPoint(x: 1024, y: 10)
        #expect(throws: InputError.pointOutsideDisplay(point, width: 1024, height: 768)) {
            try InputAction.move(to: point).validate(on: display)
        }
    }

    @Test func rejectsUnsupportedClickCounts() {
        #expect(throws: InputError.unsupportedClickCount(4)) {
            try InputAction.click(at: DisplayPoint(x: 1, y: 1), button: .left, count: 4).validate(on: display)
        }
    }

    @Test func rejectsTextThatCannotBeTyped() {
        #expect(throws: InputError.self) { try InputAction.type("naïve").validate(on: display) }
    }
}

@Suite struct DisplaySpecTests {
    @Test func rejectsUnsupportedSizes() {
        #expect(throws: DisplayError.unsupportedSize(width: 100, height: 768)) {
            try DisplaySpec(width: 100, height: 768).validate()
        }
    }

    @Test func aSpecWithAnInvalidDisplayIsInvalid() {
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: ""))
        )
        spec.display = DisplaySpec(width: 10_000, height: 768)

        #expect(throws: VirtualMachineSpecError.invalidDisplay(.unsupportedSize(width: 10_000, height: 768))) {
            try spec.validate()
        }
    }
}
