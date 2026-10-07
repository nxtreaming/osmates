/// Something a person, or an agent, does with a virtual machine's keyboard or pointer.
///
/// Points are guest pixels on the machine's display, the same coordinates as in a `Screenshot`.
public enum InputAction: Codable, Hashable, Sendable {
    /// Presses and releases a key while holding modifiers.
    case press(Keystroke)
    /// Types text as keystrokes on a US keyboard layout.
    case type(String)
    case move(to: DisplayPoint)
    /// Clicks `count` times in a row: 2 for a double click.
    case click(at: DisplayPoint, button: MouseButton, count: Int)
    /// Presses a button at one point, moves to another and releases it there.
    case drag(from: DisplayPoint, to: DisplayPoint, button: MouseButton)
    /// Turns the scroll wheel by whole notches at a point. Positive `deltaY` scrolls down, positive `deltaX` right.
    case scroll(at: DisplayPoint, deltaX: Int, deltaY: Int)

    public static let clickCounts = 1...3

    /// Checks that the action fits a display of the given size and can be typed.
    public func validate(on display: DisplaySpec) throws {
        switch self {
        case .press:
            break
        case .type(let text):
            _ = try USKeyboardLayout.keystrokes(typing: text)
        case .move(let point), .scroll(let point, _, _):
            try Self.check(point, on: display)
        case .click(let point, _, let count):
            try Self.check(point, on: display)
            guard Self.clickCounts.contains(count) else { throw InputError.unsupportedClickCount(count) }
        case .drag(let start, let end, _):
            try Self.check(start, on: display)
            try Self.check(end, on: display)
        }
    }

    private static func check(_ point: DisplayPoint, on display: DisplaySpec) throws {
        guard display.contains(point) else {
            throw InputError.pointOutsideDisplay(point, width: display.width, height: display.height)
        }
    }
}

public enum MouseButton: String, Codable, Hashable, Sendable, CaseIterable {
    case left, right, middle
}

public enum KeyModifier: String, Codable, Hashable, Sendable, CaseIterable {
    case shift, control, option, command
}

/// A key press with the modifiers held during it, such as Shift-A or Command-Q.
public struct Keystroke: Codable, Hashable, Sendable, CustomStringConvertible {
    public var key: Key
    public var modifiers: Set<KeyModifier>

    public init(_ key: Key, modifiers: Set<KeyModifier> = []) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Parses a key combination written as modifiers and a key joined by "+", such as "return", "shift+a" or
    /// "control+alt+delete". Accepts the usual modifier spellings: ctrl, alt, opt, cmd, meta, super.
    public init?(_ text: String) {
        let parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.last, let key = Key(name: last) else { return nil }
        var modifiers = Set<KeyModifier>()
        for name in parts.dropLast() {
            guard let modifier = Self.modifierNames[name] else { return nil }
            modifiers.insert(modifier)
        }
        self.init(key, modifiers: modifiers)
    }

    public var description: String {
        (KeyModifier.allCases.filter(modifiers.contains).map(\.rawValue) + [key.rawValue]).joined(separator: "+")
    }

    private static let modifierNames: [String: KeyModifier] = [
        "shift": .shift, "control": .control, "ctrl": .control, "option": .option, "alt": .option, "opt": .option,
        "command": .command, "cmd": .command, "meta": .command, "super": .command,
    ]
}

/// A key on a US keyboard, named by what is printed on it without Shift.
public enum Key: String, Codable, Hashable, Sendable, CaseIterable {
    case a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z
    case digit0 = "0"
    case digit1 = "1"
    case digit2 = "2"
    case digit3 = "3"
    case digit4 = "4"
    case digit5 = "5"
    case digit6 = "6"
    case digit7 = "7"
    case digit8 = "8"
    case digit9 = "9"
    case minus = "-"
    case equal = "="
    case leftBracket = "["
    case rightBracket = "]"
    case backslash = "\\"
    case semicolon = ";"
    case quote = "'"
    case grave = "`"
    case comma = ","
    case period = "."
    case slash = "/"
    case `return`, tab, space, delete
    case forwardDelete = "forward-delete"
    case escape
    case left, right, up, down, home, end
    case pageUp = "page-up"
    case pageDown = "page-down"
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12

    /// Looks a key up by its name, accepting common alternatives such as "enter", "esc" and "backspace".
    public init?(name: String) {
        let aliases: [String: Key] = [
            "enter": .return, "esc": .escape, "backspace": .delete, "del": .forwardDelete,
            "pageup": .pageUp, "pagedown": .pageDown,
        ]
        guard let key = Key(rawValue: name.lowercased()) ?? aliases[name.lowercased()] else { return nil }
        self = key
    }
}

/// How text maps to keystrokes on a US keyboard layout. The guest must use the same layout for the text to
/// arrive unchanged.
public enum USKeyboardLayout {
    public static func keystrokes(typing text: String) throws -> [Keystroke] {
        try text.map { character in
            guard let keystroke = keystrokes[character] else { throw InputError.unsupportedCharacter(character) }
            return keystroke
        }
    }

    private static let keystrokes: [Character: Keystroke] = {
        var map: [Character: Keystroke] = [" ": Keystroke(.space), "\n": Keystroke(.return), "\t": Keystroke(.tab)]
        let shifted: [Key: Character] = [
            .digit1: "!", .digit2: "@", .digit3: "#", .digit4: "$", .digit5: "%", .digit6: "^", .digit7: "&",
            .digit8: "*", .digit9: "(", .digit0: ")", .minus: "_", .equal: "+", .leftBracket: "{",
            .rightBracket: "}", .backslash: "|", .semicolon: ":", .quote: "\"", .grave: "~", .comma: "<",
            .period: ">", .slash: "?",
        ]
        for key in Key.allCases where key.rawValue.count == 1 {
            let character = Character(key.rawValue)
            map[character] = Keystroke(key)
            if character.isLetter {
                map[Character(key.rawValue.uppercased())] = Keystroke(key, modifiers: [.shift])
            } else if let shiftedCharacter = shifted[key] {
                map[shiftedCharacter] = Keystroke(key, modifiers: [.shift])
            }
        }
        return map
    }()
}

public enum InputError: Error, Hashable, Sendable {
    case unsupportedCharacter(Character)
    case pointOutsideDisplay(DisplayPoint, width: Int, height: Int)
    case unsupportedClickCount(Int)
}

extension InputError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unsupportedCharacter(let character):
            "\"\(character)\" cannot be typed on a US keyboard layout."
        case .pointOutsideDisplay(let point, let width, let height):
            "\(point) is outside the \(width) x \(height) display."
        case .unsupportedClickCount(let count):
            "A click count of \(count) is not supported; use \(InputAction.clickCounts)."
        }
    }
}
