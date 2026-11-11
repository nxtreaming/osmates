import Foundation
import Testing

@testable import OSMatesDomain

// The guest agent's events: every key's Linux code as linux/input-event-codes.h numbers it, through the usage the
// engine's USB keyboard reports, the 8 bytes of virtio_input_event, and the tablet's axis (ADR-0175).
@Suite struct LinuxInputTests {
    // linux/input-event-codes.h, by the name of each code.
    static let header: [Key: (name: String, code: UInt16)] = [
        .escape: ("KEY_ESC", 1), .digit1: ("KEY_1", 2), .digit2: ("KEY_2", 3), .digit3: ("KEY_3", 4),
        .digit4: ("KEY_4", 5), .digit5: ("KEY_5", 6), .digit6: ("KEY_6", 7), .digit7: ("KEY_7", 8),
        .digit8: ("KEY_8", 9), .digit9: ("KEY_9", 10), .digit0: ("KEY_0", 11), .minus: ("KEY_MINUS", 12),
        .equal: ("KEY_EQUAL", 13), .delete: ("KEY_BACKSPACE", 14), .tab: ("KEY_TAB", 15), .q: ("KEY_Q", 16),
        .w: ("KEY_W", 17), .e: ("KEY_E", 18), .r: ("KEY_R", 19), .t: ("KEY_T", 20), .y: ("KEY_Y", 21),
        .u: ("KEY_U", 22), .i: ("KEY_I", 23), .o: ("KEY_O", 24), .p: ("KEY_P", 25),
        .leftBracket: ("KEY_LEFTBRACE", 26), .rightBracket: ("KEY_RIGHTBRACE", 27), .return: ("KEY_ENTER", 28),
        .control: ("KEY_LEFTCTRL", 29), .a: ("KEY_A", 30), .s: ("KEY_S", 31), .d: ("KEY_D", 32), .f: ("KEY_F", 33),
        .g: ("KEY_G", 34), .h: ("KEY_H", 35), .j: ("KEY_J", 36), .k: ("KEY_K", 37), .l: ("KEY_L", 38),
        .semicolon: ("KEY_SEMICOLON", 39), .quote: ("KEY_APOSTROPHE", 40), .grave: ("KEY_GRAVE", 41),
        .shift: ("KEY_LEFTSHIFT", 42), .backslash: ("KEY_BACKSLASH", 43), .z: ("KEY_Z", 44), .x: ("KEY_X", 45),
        .c: ("KEY_C", 46), .v: ("KEY_V", 47), .b: ("KEY_B", 48), .n: ("KEY_N", 49), .m: ("KEY_M", 50),
        .comma: ("KEY_COMMA", 51), .period: ("KEY_DOT", 52), .slash: ("KEY_SLASH", 53),
        .rightShift: ("KEY_RIGHTSHIFT", 54), .keypadMultiply: ("KEY_KPASTERISK", 55), .option: ("KEY_LEFTALT", 56),
        .space: ("KEY_SPACE", 57), .capsLock: ("KEY_CAPSLOCK", 58), .f1: ("KEY_F1", 59), .f2: ("KEY_F2", 60),
        .f3: ("KEY_F3", 61), .f4: ("KEY_F4", 62), .f5: ("KEY_F5", 63), .f6: ("KEY_F6", 64), .f7: ("KEY_F7", 65),
        .f8: ("KEY_F8", 66), .f9: ("KEY_F9", 67), .f10: ("KEY_F10", 68), .numLock: ("KEY_NUMLOCK", 69),
        .scrollLock: ("KEY_SCROLLLOCK", 70), .keypad7: ("KEY_KP7", 71), .keypad8: ("KEY_KP8", 72),
        .keypad9: ("KEY_KP9", 73), .keypadMinus: ("KEY_KPMINUS", 74), .keypad4: ("KEY_KP4", 75),
        .keypad5: ("KEY_KP5", 76), .keypad6: ("KEY_KP6", 77), .keypadPlus: ("KEY_KPPLUS", 78),
        .keypad1: ("KEY_KP1", 79), .keypad2: ("KEY_KP2", 80), .keypad3: ("KEY_KP3", 81), .keypad0: ("KEY_KP0", 82),
        .keypadDecimal: ("KEY_KPDOT", 83), .intlBackslash: ("KEY_102ND", 86), .f11: ("KEY_F11", 87),
        .f12: ("KEY_F12", 88), .intlRo: ("KEY_RO", 89), .convert: ("KEY_HENKAN", 92),
        .kanaMode: ("KEY_KATAKANAHIRAGANA", 93), .nonConvert: ("KEY_MUHENKAN", 94),
        .keypadEnter: ("KEY_KPENTER", 96), .rightControl: ("KEY_RIGHTCTRL", 97),
        .keypadDivide: ("KEY_KPSLASH", 98), .printScreen: ("KEY_SYSRQ", 99), .rightOption: ("KEY_RIGHTALT", 100),
        .home: ("KEY_HOME", 102), .up: ("KEY_UP", 103), .pageUp: ("KEY_PAGEUP", 104), .left: ("KEY_LEFT", 105),
        .right: ("KEY_RIGHT", 106), .end: ("KEY_END", 107), .down: ("KEY_DOWN", 108),
        .pageDown: ("KEY_PAGEDOWN", 109), .insert: ("KEY_INSERT", 110), .forwardDelete: ("KEY_DELETE", 111),
        .keypadEqual: ("KEY_KPEQUAL", 117), .pause: ("KEY_PAUSE", 119), .keypadComma: ("KEY_KPCOMMA", 121),
        .lang1: ("KEY_HANGEUL", 122), .lang2: ("KEY_HANJA", 123), .intlYen: ("KEY_YEN", 124),
        .command: ("KEY_LEFTMETA", 125), .rightCommand: ("KEY_RIGHTMETA", 126), .menu: ("KEY_COMPOSE", 127),
        .f13: ("KEY_F13", 183), .f14: ("KEY_F14", 184), .f15: ("KEY_F15", 185), .f16: ("KEY_F16", 186),
        .f17: ("KEY_F17", 187), .f18: ("KEY_F18", 188), .f19: ("KEY_F19", 189), .f20: ("KEY_F20", 190),
        .f21: ("KEY_F21", 191), .f22: ("KEY_F22", 192), .f23: ("KEY_F23", 193), .f24: ("KEY_F24", 194),
    ]

    @Test func everyKeyHasTheCodeLinuxGivesItsUSBUsage() {
        #expect(Set(Self.header.keys) == Set(Key.allCases), "the table names every key")
        for key in Key.allCases {
            guard let expected = Self.header[key] else { continue }
            #expect(LinuxKeyCodes.code(of: key) == expected.code, "\(key): \(expected.name)")
            #expect(LinuxInputDevices.keyCodes.contains(LinuxKeyCodes.code(of: key)), "\(key) is a key of the keyboard")
        }
        #expect(Set(Key.allCases.map(LinuxKeyCodes.code(of:))).count == Key.allCases.count, "no two keys share one")
    }

    // Linux's own table: the non-US hash key is Backslash as on a PC, and usages Linux has no key for give none.
    @Test func usagesLinuxHasNoKeyForGiveNone() {
        #expect(LinuxKeyCodes.code(ofUsage: 0x32) == 43)
        #expect(LinuxKeyCodes.code(ofUsage: 0x00) == nil && LinuxKeyCodes.code(ofUsage: 0x03) == nil)
        #expect(LinuxKeyCodes.code(ofUsage: 0x82) == nil && LinuxKeyCodes.code(ofUsage: 0xFF) == nil)
        #expect(LinuxKeyCodes.code(ofUsage: 0x7F) == 113, "KEY_MUTE")
    }

    @Test func theButtonsAreLinuxsMouseButtons() {
        let codes = MouseButton.allCases.map(LinuxInputDevices.code(of:))
        #expect(codes == [0x110, 0x111, 0x112, 0x113, 0x114], "BTN_LEFT, BTN_RIGHT, BTN_MIDDLE, BTN_SIDE, BTN_EXTRA")
        #expect(codes.allSatisfy(LinuxInputDevices.buttonCodes.contains))
        #expect(!LinuxInputDevices.keyCodes.overlaps(LinuxInputDevices.buttonCodes))
    }

    @Test func anEventIsVirtioInputsEightBytes() {
        let key = LinuxInputEvent.key(30, isDown: true)
        #expect(key.bytes == [0x01, 0, 30, 0, 1, 0, 0, 0])
        let wheel = LinuxInputEvent.relative(LinuxInputDevices.wheelHighResolution, -360)
        #expect(wheel.bytes == [0x02, 0, 0x0B, 0, 0x98, 0xFE, 0xFF, 0xFF])
        let light = LinuxInputEvent(type: LinuxInputEvent.ledType, code: LinuxInputDevices.capsLock, value: 1)
        #expect(light.bytes == [0x11, 0, 1, 0, 1, 0, 0, 0])
        for event in [key, wheel, light, .report, .absolute(LinuxInputDevices.y, 32767)] {
            #expect(LinuxInputEvent(event.bytes) == event)
        }
        #expect(LinuxInputEvent(Data([1, 2, 3])) == nil && LinuxInputEvent([UInt8](repeating: 0, count: 9)) == nil)
    }

    // The guest scales the axis back as libinput does, value × size / 32768, to the pixel sent, after a resize too.
    @Test(arguments: [(1280, 800), (1600, 900), (2880, 1800), (4088, 4095), (1, 1)])
    func theTabletsAxisLandsOnThePixel(width: Int, height: Int) {
        for (x, y) in [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1), (width / 2, height / 2)] {
            let (valueX, valueY) = (LinuxInputDevices.position(x, of: width), LinuxInputDevices.position(y, of: height))
            #expect((0...LinuxInputDevices.tabletMaximum).contains(valueX))
            #expect((0...LinuxInputDevices.tabletMaximum).contains(valueY))
            #expect(Int(valueX) * width / 32768 == x && Int(valueY) * height / 32768 == y, "\(x),\(y)")
        }
    }
}
