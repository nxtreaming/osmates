import Foundation

// The keyboard layout a Windows guest's typed keys go through now, as its agent's keyboard/layout reports it: for each
// main-block key, its virtual key and what it types alone, with Shift, with AltGr and with both (ADR-0115).
public struct GuestKeyboardLayout: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        // A set 1 scan code.
        public var scan: UInt16
        public var vk: UInt8
        public var shift: Bool
        public var altgr: Bool
        // One character; a dead key's spacing form.
        public var text: String
        public var dead: Bool

        public init(scan: UInt16, vk: UInt8, shift: Bool = false, altgr: Bool = false, text: String, dead: Bool = false)
        {
            self.scan = scan
            self.vk = vk
            self.shift = shift
            self.altgr = altgr
            self.text = text
            self.dead = dead
        }

        var isValid: Bool {
            guard GuestKeyboardLayout.keys[scan] != nil, (0x01...0xFE).contains(vk), text.unicodeScalars.count == 1,
                let scalar = text.unicodeScalars.first
            else { return false }
            return scalar.properties.generalCategory != .control && !scalar.properties.isNoncharacterCodePoint
        }

        // The modifier keys held around the key, in press order: AltGr is what Windows sees from Left Control with
        // Right Alt, the state the agent read the map in.
        var held: [Key] {
            (shift ? [.shift] : []) + (altgr ? [.control, .rightOption] : [])
        }
    }

    public static let maximumEntries = 256

    // The agent's identifier of the layout, HKL as 8 hex digits.
    public var layout: String
    public var keys: [Entry]

    // Entries the scan codes below lack, with a VK outside 0x01-0xFE, more or less than one character or a control
    // character are dropped; a layout's map without a plain Space that types " " is none.
    public init?(layout: String, keys: [Entry]) {
        guard layout.isASCIIHex(count: 8, allowingUppercase: true) else { return nil }
        let kept = Array(keys.prefix(Self.maximumEntries).filter(\.isValid))
        guard kept.contains(where: { $0.scan == 0x39 && !$0.shift && !$0.altgr && !$0.dead && $0.text == " " }) else {
            return nil
        }
        self.layout = layout.uppercased()
        self.keys = kept
    }

    private enum CodingKeys: String, CodingKey {
        case layout, keys
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try container.decode([Entry].self, forKey: .keys)
        guard entries.count <= Self.maximumEntries,
            let layout = GuestKeyboardLayout(layout: try container.decode(String.self, forKey: .layout), keys: entries)
        else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "not a keyboard layout"))
        }
        self = layout
    }

    // The keys a map covers by their set 1 scan codes, named by their place on a US keyboard.
    public static let keys: [UInt16: Key] = {
        var keys: [UInt16: Key] = [0x39: .space, 0x56: .intlBackslash, 0x73: .intlRo, 0x7D: .intlYen]
        let rows: [(UInt16, [Key])] = [
            (
                0x02,
                [
                    .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9, .digit0, .minus,
                    .equal,
                ]
            ),
            (0x10, [.q, .w, .e, .r, .t, .y, .u, .i, .o, .p, .leftBracket, .rightBracket]),
            (0x1E, [.a, .s, .d, .f, .g, .h, .j, .k, .l, .semicolon, .quote, .grave]),
            (0x2B, [.backslash, .z, .x, .c, .v, .b, .n, .m, .comma, .period, .slash]),
        ]
        for (first, row) in rows {
            for (offset, key) in row.enumerated() {
                keys[first + UInt16(offset)] = key
            }
        }
        return keys
    }()

    // Each character on one key with the fewest held keys, or, a printable ASCII character only, as its dead key then
    // Space: some layouts compose a dead key and Space into another character than the one it shows. Return and Tab
    // are their own keys. Consecutive keys with the same held keys share a run, and a dead key is a run of its own. Everything
    // is mapped before the first key goes; a character the layout cannot type refuses the whole text.
    public func runs(typing text: String) throws(TypingRefusal) -> [KeystrokeRun] {
        var runs: [KeystrokeRun] = []
        // A dead key's run takes no other key.
        var sealed = false
        func append(_ key: Key, holding held: [Key], alone: Bool = false) {
            if !alone, !sealed, let last = runs.last, last.modifiers == held {
                runs[runs.count - 1].keys.append(key)
            } else {
                runs.append(KeystrokeRun(modifiers: held, keys: [key]))
            }
            sealed = false
        }
        guard let space = Self.keys[0x39] else { return [] }
        for character in text.precomposedStringWithCanonicalMapping {
            switch character {
            case "\n", "\r\n":
                append(.return, holding: [])
                continue
            case "\t":
                append(.tab, holding: [])
                continue
            default:
                break
            }
            let typed = String(character)
            if let entry = typing(typed, dead: false), let key = Self.keys[entry.scan] {
                append(key, holding: entry.held)
            } else if typed.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }),
                let entry = typing(typed, dead: true), let key = Self.keys[entry.scan]
            {
                append(key, holding: entry.held, alone: true)
                sealed = true
                append(space, holding: [])
            } else {
                throw .character(typed, layout: .windows(layout))
            }
        }
        return runs
    }

    private func typing(_ text: String, dead: Bool) -> Entry? {
        keys.filter { $0.text == text && $0.dead == dead }.min { $0.held.count < $1.held.count }
    }

    // The key that has a virtual key without Shift or AltGr: the letter or digit a Windows shortcut follows.
    public func key(forVirtualKey vk: UInt8) -> Key? {
        keys.first { $0.vk == vk && !$0.shift && !$0.altgr }.flatMap { Self.keys[$0.scan] }
    }

    // A letter's or digit's virtual key is its upper-case ASCII code.
    public static func virtualKey(of key: Key) -> UInt8? {
        guard key.isLetterOrDigit, let ascii = key.rawValue.uppercased().unicodeScalars.first?.value else { return nil }
        return UInt8(ascii)
    }
}
