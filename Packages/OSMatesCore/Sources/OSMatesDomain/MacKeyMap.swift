import Foundation

// What each typing key of a Mac keyboard layout gives, as UCKeyTranslate reads the Mac's copy of the layout a macOS
// guest uses: alone, with Shift, with Option, with both, and with Command, by key code as macOS names it for the
// keyboard's kind (ADR-0125).
public struct MacKeyMap: Hashable, Sendable {
    public enum Layer: CaseIterable, Hashable, Sendable {
        case plain, shift, option, shiftOption, command

        // The modifier keys held around the key, in press order.
        public var held: [Key] {
            switch self {
            case .plain, .command: []
            case .shift: [.shift]
            case .option: [.option]
            case .shiftOption: [.shift, .option]
            }
        }
    }

    public struct Entry: Hashable, Sendable {
        public var code: UInt16
        public var layer: Layer
        // One character; a dead key's spacing form, which it gives before Space.
        public var text: String
        public var dead: Bool

        public init(code: UInt16, layer: Layer, text: String, dead: Bool = false) {
            self.code = code
            self.layer = layer
            self.text = text
            self.dead = dead
        }
    }

    // Text Input Sources' identifier, such as com.apple.keylayout.Dvorak.
    public var layout: String
    public var kind: MacKeyboardKind
    public var entries: [Entry]

    public init(layout: String, kind: MacKeyboardKind, entries: [Entry]) {
        self.layout = layout
        self.kind = kind
        self.entries = entries.filter { MacKeyCodes.key(for: $0.code, kind: kind) != nil && $0.text.count == 1 }
            .sorted { $0.code < $1.code }
    }

    // The digit row, the letter rows and Space, the ISO key, and the JIS keys ¥ and ろ.
    public static let typingCodes: [UInt16] =
        (0x00...0x32).filter { $0 != 0x24 && $0 != 0x30 }.map(UInt16.init) + [0x5D, 0x5E]
    public static let space: UInt16 = 0x31

    // Exactly U.S. and ABC type as OSMates' U.S. keystrokes; any other layout, Apple's U.S. variants included, maps.
    public static func typesAsUS(_ id: String) -> Bool {
        id == MacOSLocale.us || id == MacOSLocale.abc
    }

    // A layout ID OSMates takes from a guest: what Text Input Sources names, printable and bounded.
    public static func isLayoutID(_ id: String) -> Bool {
        (1...GuestLocaleState.maximumIDBytes).contains(id.utf8.count) && id.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil
    }

    // Each character on one key with the fewest of Shift and Option, or, a printable ASCII character only, as its dead
    // key then Space. Return and Tab are their own keys. Consecutive keys with the same held keys share a run, and a
    // dead key is a run of its own. A character the layout cannot give refuses the whole text before any key.
    public func runs(typing text: String) throws(TypingRefusal) -> [KeystrokeRun] {
        var runs: [KeystrokeRun] = []
        var sealed = false
        func append(_ key: Key, holding held: [Key], alone: Bool = false) {
            if !alone, !sealed, let last = runs.last, last.modifiers == held {
                runs[runs.count - 1].keys.append(key)
            } else {
                runs.append(KeystrokeRun(modifiers: held, keys: [key]))
            }
            sealed = false
        }
        guard let space = MacKeyCodes.key(for: Self.space, kind: kind) else { return [] }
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
            if let entry = typing(typed, dead: false), let key = MacKeyCodes.key(for: entry.code, kind: kind) {
                append(key, holding: entry.layer.held)
            } else if typed.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }),
                let entry = typing(typed, dead: true), let key = MacKeyCodes.key(for: entry.code, kind: kind)
            {
                append(key, holding: entry.layer.held, alone: true)
                sealed = true
                append(space, holding: [])
            } else {
                throw .character(typed, layout: .macOS(layout))
            }
        }
        return runs
    }

    private func typing(_ text: String, dead: Bool) -> Entry? {
        entries.filter { $0.layer != .command && $0.text == text && $0.dead == dead }
            .min { $0.layer.held.count < $1.layer.held.count }
    }

    // The key that gives a letter or digit: in the Command layer with Command held, else in the plain layer. A menu's
    // key equivalent matches the character the layout gives under Command, so cmd+v pastes on Dvorak. Nil when no key
    // gives it; the key's own place wins a tie.
    public func shortcutKey(for key: Key, command: Bool) -> Key? {
        guard key.isLetterOrDigit else { return nil }
        let layer: Layer = command ? .command : .plain
        let giving = entries.filter {
            $0.layer == layer && !$0.dead && $0.text.lowercased() == key.rawValue
        }
        let entry = giving.first { MacKeyCodes.key(for: $0.code, kind: kind) == key } ?? giving.first
        return entry.flatMap { MacKeyCodes.key(for: $0.code, kind: kind) }
    }
}
