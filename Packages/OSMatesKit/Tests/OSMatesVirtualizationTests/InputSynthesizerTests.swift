import AppKit
import IOKit.hidsystem
import OSMatesDomain
import Testing

@testable import OSMatesVirtualization

// Agents' keys on Virtualization.framework's keyboards: the ANSI codes of the keys' places, what the USB keyboard
// drops refused, and the person's held modifiers in every event (ADR-0054).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct InputSynthesizerTests {
    let record = InputRecord()
    let state = InputState()
    let window: NSWindow
    let view: RecordingView

    init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered,
            defer: true)
        view = RecordingView(record)
        window.contentView = view
    }

    func synthesizer(_ keyboard: FrameworkKeyboard = .usb) -> InputSynthesizer {
        InputSynthesizer(view: view, display: DisplaySpec(width: 100, height: 100), state: state, keyboard: keyboard)
    }

    @Test func theNewKeysUseTheANSIConvention() async throws {
        try await synthesizer().perform([.press(Keystroke(.intlBackslash)), .press(Keystroke(.grave))])
        try await synthesizer(.mac).perform([.press(Keystroke(.intlYen))])
        #expect(record.names == ["down 10 0", "up 10", "down 50 0", "up 50", "down 93 0", "up 93"])
    }

    // Seen on this Mac: Help, the context menu key and the JIS keys reach no Linux guest through the USB keyboard.
    @Test(arguments: [Key.intlYen, .intlRo, .keypadComma, .lang1, .lang2, .insert, .menu])
    func theUSBKeyboardRefusesTheKeysItDrops(key: Key) async {
        await #expect(throws: InputError.unsupportedKey(key)) { try await synthesizer().perform([.keyDown(key)]) }
        #expect(record.entries.isEmpty)
    }

    // Shift+Insert, a Linux paste, would leave Shift down in the guest, and in every key the person types after.
    @Test func aRefusedChordLeavesNothingDown() async {
        await #expect(throws: InputError.unsupportedKey(.insert)) {
            try await synthesizer().perform([.press(Keystroke(.insert, modifiers: [.shift]))])
        }
        await #expect(throws: InputError.unsupportedKey(.intlYen)) {
            try await synthesizer().perform([.keyDown(.shift), .keyDown(.intlYen)])
        }
        #expect(record.entries.isEmpty)
        #expect(!state.combinedFlags.contains(.shift))
    }

    @Test(arguments: [Key.kanaMode, .convert, .nonConvert, .printScreen])
    func kanaModeConvertAndNonConvertAreRefused(key: Key) async {
        await #expect(throws: InputError.unsupportedKey(key)) { try await synthesizer(.mac).perform([.keyDown(key)]) }
    }

    @Test func personHeldControlRidesOnAnAgentsClick() async throws {
        state.personModifiers = [.control]
        try await synthesizer().perform([
            .click(at: DisplayPoint(x: 5, y: 5), button: .left, count: 1, modifiers: [.shift])
        ])
        let control = NSEvent.ModifierFlags.control.rawValue | UInt(NX_DEVICELCTLKEYMASK)
        let shift = NSEvent.ModifierFlags.shift.rawValue | UInt(NX_DEVICELSHIFTKEYMASK)
        #expect(record.names.first == "flags \(MacKeyCodes.code(of: .shift)!) \(control | shift)")
        #expect(record.names.contains("click \(control | shift)"))
        #expect(record.names.last == "flags \(MacKeyCodes.code(of: .shift)!) \(control)", "Shift up, Control kept")
    }
}
