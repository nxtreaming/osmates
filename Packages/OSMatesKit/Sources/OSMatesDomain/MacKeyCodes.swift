import Foundation

// The layout kind of the Mac keyboard an event came from, as HIToolbox's KBGetLayoutType tells it.
public enum MacKeyboardKind: String, Codable, Hashable, Sendable, CaseIterable {
    case ansi, iso, jis
}

// By the key's place: Help sits where PC keyboards have Insert, and keypad Clear where they have Num Lock.
public enum MacKeyCodes {
    // A Mac code in the ANSI convention, which the framework's keyboard takes: 50 the key left of 1, 10 the ISO key
    // next to left Shift. Nil for a key no Mac keyboard has.
    public static func code(of key: Key) -> UInt16? {
        codes[key]
    }

    // macOS names the two keys of ISO keyboards the other way round: there 10 is the key left of 1 and 50 the key next
    // to left Shift, as German layouts show (10 gives ^, 50 gives <).
    public static func key(for code: UInt16, kind: MacKeyboardKind = .ansi) -> Key? {
        guard kind == .iso else { return keys[code] }
        switch code {
        case isoSection: return .grave
        case ansiGrave: return .intlBackslash
        default: return keys[code]
        }
    }

    // Virtualization.framework's USB keyboard, which Linux guests get, turns Mac codes into usages by a table of its
    // own: Help, the context menu key and the JIS keys reached no Linux guest, whatever keyboard type the event had
    // (2026-10-14).
    public static let droppedByTheFrameworksUSBKeyboard: Set<Key> = [
        .insert, .menu, .intlYen, .intlRo, .keypadComma, .lang1, .lang2,
    ]

    public static let capsLock: UInt16 = 0x39
    // The fn key, which changes the modifier flags but is no key of a PC keyboard.
    public static let function: UInt16 = 0x3F
    private static let isoSection: UInt16 = 0x0A
    private static let ansiGrave: UInt16 = 0x32

    // NX_DEVICE*KEYMASK of IOKit's IOLLEvent.h, by which hardware events tell the left key from the right one.
    public static func deviceFlag(of key: Key) -> UInt? {
        switch key {
        case .control: 0x0001
        case .shift: 0x0002
        case .rightShift: 0x0004
        case .command: 0x0008
        case .rightCommand: 0x0010
        case .option: 0x0020
        case .rightOption: 0x0040
        case .rightControl: 0x2000
        default: nil
        }
    }

    private static let table: [(Key, UInt16)] = [
        (.a, 0x00), (.s, 0x01), (.d, 0x02), (.f, 0x03), (.h, 0x04), (.g, 0x05), (.z, 0x06), (.x, 0x07), (.c, 0x08),
        (.v, 0x09), (.intlBackslash, 0x0A), (.b, 0x0B), (.q, 0x0C), (.w, 0x0D), (.e, 0x0E), (.r, 0x0F), (.y, 0x10),
        (.t, 0x11), (.digit1, 0x12), (.digit2, 0x13), (.digit3, 0x14), (.digit4, 0x15), (.digit6, 0x16),
        (.digit5, 0x17), (.equal, 0x18), (.digit9, 0x19), (.digit7, 0x1A), (.minus, 0x1B), (.digit8, 0x1C),
        (.digit0, 0x1D), (.rightBracket, 0x1E), (.o, 0x1F), (.u, 0x20), (.leftBracket, 0x21), (.i, 0x22), (.p, 0x23),
        (.return, 0x24), (.l, 0x25), (.j, 0x26), (.quote, 0x27), (.k, 0x28), (.semicolon, 0x29),
        (.backslash, 0x2A), (.comma, 0x2B), (.slash, 0x2C), (.n, 0x2D), (.m, 0x2E), (.period, 0x2F), (.tab, 0x30),
        (.space, 0x31), (.grave, 0x32), (.delete, 0x33), (.escape, 0x35), (.rightCommand, 0x36), (.command, 0x37),
        (.shift, 0x38), (.capsLock, 0x39), (.option, 0x3A), (.control, 0x3B), (.rightShift, 0x3C),
        (.rightOption, 0x3D), (.rightControl, 0x3E), (.f17, 0x40), (.keypadDecimal, 0x41), (.keypadMultiply, 0x43),
        (.keypadPlus, 0x45), (.numLock, 0x47), (.keypadDivide, 0x4B), (.keypadEnter, 0x4C), (.keypadMinus, 0x4E),
        (.f18, 0x4F), (.f19, 0x50), (.keypadEqual, 0x51), (.keypad0, 0x52), (.keypad1, 0x53), (.keypad2, 0x54),
        (.keypad3, 0x55), (.keypad4, 0x56), (.keypad5, 0x57), (.keypad6, 0x58), (.keypad7, 0x59), (.f20, 0x5A),
        (.keypad8, 0x5B), (.keypad9, 0x5C), (.intlYen, 0x5D), (.intlRo, 0x5E), (.keypadComma, 0x5F), (.f5, 0x60),
        (.f6, 0x61), (.f7, 0x62), (.f3, 0x63), (.f8, 0x64), (.f9, 0x65), (.lang2, 0x66), (.f11, 0x67),
        (.lang1, 0x68), (.f13, 0x69), (.f16, 0x6A), (.f14, 0x6B), (.f10, 0x6D), (.menu, 0x6E), (.f12, 0x6F),
        (.f15, 0x71), (.insert, 0x72), (.home, 0x73), (.pageUp, 0x74), (.forwardDelete, 0x75), (.f4, 0x76),
        (.end, 0x77), (.f2, 0x78), (.pageDown, 0x79), (.f1, 0x7A), (.left, 0x7B), (.right, 0x7C), (.down, 0x7D),
        (.up, 0x7E),
    ]

    private static let codes = Dictionary(uniqueKeysWithValues: table)
    private static let keys = Dictionary(uniqueKeysWithValues: table.map { ($1, $0) })
}
