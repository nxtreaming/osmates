import AppKit
import IOKit.hidsystem
import OSMatesDomain
import OSMatesPlatform
import Testing

// A key event's key by its place on the keyboard it came from, and the modifiers the Mac had down (ADR-0054). On the
// main actor, as AppKit's events and Text Input Sources are, which SystemHostLocaleTests calls in the same process.
@MainActor @Suite struct MacKeyEventTests {
    // A key event as the keyboard of `type` sends it; 40 is an ANSI type, 41 an ISO one and 42 a JIS one.
    static func event(code: UInt16, keyboardType: Int64?, flags: CGEventFlags = []) throws -> MacKeyEvent {
        let made = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        if let keyboardType {
            made.setIntegerValueField(.keyboardEventKeyboardType, value: keyboardType)
        }
        made.flags = flags
        return MacKeyEvent(try #require(NSEvent(cgEvent: made)))
    }

    @Test func readsTheKeyboardKindFromTheEvent() throws {
        #expect(try Self.event(code: 10, keyboardType: 40).key == .intlBackslash)
        #expect(try Self.event(code: 10, keyboardType: 41).key == .grave)
        #expect(try Self.event(code: 50, keyboardType: 40).key == .grave)
        #expect(try Self.event(code: 50, keyboardType: 41).key == .intlBackslash)
        #expect(try Self.event(code: 0x5D, keyboardType: 42).key == .intlYen)
        #expect(try Self.event(code: 0x68, keyboardType: 42).key == .lang1)
        #expect(MacKeyEvent.kind(ofKeyboardType: 41) == .iso && MacKeyEvent.kind(ofKeyboardType: 42) == .jis)
        #expect(MacKeyEvent.kind(ofKeyboardType: 0x7FFF) == .ansi, "unknown")
    }

    @Test func readsTheModifiersByTheirSide() throws {
        let flags = CGEventFlags(
            rawValue: CGEventFlags.maskCommand.rawValue | UInt64(NX_DEVICERCMDKEYMASK) | CGEventFlags.maskShift.rawValue
                | UInt64(NX_DEVICELSHIFTKEYMASK))
        #expect(try Self.event(code: 0, keyboardType: 40, flags: flags).modifierKeys == [.rightCommand, .shift])
    }

    // A synthesized event may say only that a key of the kind is down, so neither side is taken for released.
    @Test func takesBothSidesWhenTheFlagsDoNotTell() throws {
        #expect(
            try Self.event(code: 0, keyboardType: 40, flags: .maskControl).modifierKeys == [.control, .rightControl])
        #expect(MacKeyEvent.modifierKeys(of: []) == [])
    }

    // Key equivalents match what the layout types with Command alone: with Control down AppKit gives a control
    // character (ADR-0113).
    @Test func commandCharactersDoNotDependOnControl() throws {
        let control = try Self.event(code: 0x23, keyboardType: 40, flags: .maskControl)
        let plain = try Self.event(code: 0x23, keyboardType: 40)

        #expect(control.event.characters == "\u{10}")
        #expect(control.commandCharacters != nil && control.commandCharacters == plain.commandCharacters)
    }

    @Test func tellsAModifiersPressFromItsRelease() throws {
        let flags = CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | UInt64(NX_DEVICERSHIFTKEYMASK))
        let made = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0x38, keyDown: true))
        made.type = .flagsChanged
        made.flags = flags
        let leftUp = MacKeyEvent(try #require(NSEvent(cgEvent: made)))
        #expect(leftUp.key == .shift && !leftUp.isDown, "the right Shift is the one down")
    }
}
