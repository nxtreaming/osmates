import Foundation

// Something a person, or an agent, does with a virtual machine's keyboard or pointer.
//
// Points are guest pixels on the machine's display, the same coordinates as in a `Screenshot`. Keys and buttons
// that go down stay down until they come up, and the pointer drags while a button is down.
public enum InputAction: Codable, Hashable, Sendable {
    // Presses and releases a key while holding modifiers.
    case press(Keystroke)
    case keyDown(Key)
    case keyUp(Key)
    // Types text as keystrokes on the guest's keyboard layout, at the keyboard's pace (ADR-0066): on Windows the layout
    // its agent reports, otherwise, and when it reports none on a machine installed with US, a US layout (ADR-0115).
    case type(String)
    // Text the worker mapped to the guest's layout: each run's modifier keys held, in order, around its keys. Only the
    // worker makes it; osmatesd refuses it from clients (ADR-0115).
    case keystrokes([KeystrokeRun])
    // Puts text on the clipboard of the user signed in at the guest's screen and presses the paste shortcut, so that
    // it arrives whatever the guest's keyboard layout.
    case paste(String)
    case move(to: DisplayPoint)
    // Clicks `count` times in a row (2 for a double click) while holding modifiers.
    case click(at: DisplayPoint, button: MouseButton, count: Int, modifiers: Set<KeyModifier>)
    case buttonDown(MouseButton, at: DisplayPoint)
    case buttonUp(MouseButton, at: DisplayPoint)
    // Presses a button at the first point, moves through the others and releases it at the last.
    case drag(path: [DisplayPoint], button: MouseButton, modifiers: Set<KeyModifier>)
    // Turns the scroll wheel at a point, in notches. Positive `deltaY` scrolls down, positive `deltaX` right.
    case scroll(at: DisplayPoint, deltaX: Double, deltaY: Double, modifiers: Set<KeyModifier>)

    public static let clickCounts = 1...3
    // A notch's travel in pixels, for vocabularies that scroll by pixels.
    public static let pixelsPerNotch = 100.0
    public static let maximumNotches = 1000.0

    // Checks that the action can be carried out on some display: what it types, its clicks, its path and its scroll.
    public func validate() throws {
        switch self {
        case .press, .keyDown, .keyUp, .move, .buttonDown, .buttonUp:
            break
        case .type(let text):
            // A layout maps the rest, or refuses it before anything is typed.
            if let scalar = text.unicodeScalars.first(where: {
                $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t"
            }) {
                throw InputError.unsupportedCharacter(Character(scalar))
            }
        case .keystrokes(let runs):
            for run in runs {
                guard run.modifiers.allSatisfy({ $0.modifier != nil }),
                    run.keys.allSatisfy({ $0.modifier == nil }), !run.keys.isEmpty
                else { throw InputError.invalidKeystrokes }
            }
        case .paste(let text):
            guard !text.isEmpty, !text.contains("\0") else { throw InputError.unpastableText }
        case .click(_, _, let count, _):
            guard Self.clickCounts.contains(count) else { throw InputError.unsupportedClickCount(count) }
        case .drag(let path, _, _):
            guard path.count >= 2 else { throw InputError.shortDragPath }
        case .scroll(_, let deltaX, let deltaY, _):
            guard deltaX.isFinite, deltaY.isFinite, abs(deltaX) <= Self.maximumNotches,
                abs(deltaY) <= Self.maximumNotches
            else { throw InputError.invalidScroll }
        }
    }

    // Also checks that its points are on a display of this size, the one it shows when the action runs.
    public func validate(width: Int, height: Int) throws {
        try validate { _ in (width, height) }
    }

    // Also checks each point against the size of its display, nil for one the machine does not show now.
    public func validate(sizes: (_ display: Int) -> (width: Int, height: Int)?) throws {
        try validate()
        for point in points {
            guard let (width, height) = sizes(point.display) else { throw InputError.displayNotShown(point.display) }
            guard (0..<width).contains(point.x), (0..<height).contains(point.y) else {
                throw InputError.pointOutsideDisplay(point, width: width, height: height)
            }
        }
    }

    // The displays its points are on, in order.
    public var displays: [Int] {
        var seen: [Int] = []
        for point in points where !seen.contains(point.display) {
            seen.append(point.display)
        }
        return seen
    }

    public var points: [DisplayPoint] {
        switch self {
        case .press, .keyDown, .keyUp, .type, .keystrokes, .paste: []
        case .move(let point), .click(let point, _, _, _), .buttonDown(_, let point), .buttonUp(_, let point),
            .scroll(let point, _, _, _):
            [point]
        case .drag(let path, _, _): path
        }
    }

    public var button: MouseButton? {
        switch self {
        case .click(_, let button, _, _), .buttonDown(let button, _), .buttonUp(let button, _), .drag(_, let button, _):
            button
        case .press, .keyDown, .keyUp, .type, .keystrokes, .paste, .move, .scroll: nil
        }
    }

    // Text the worker did not map is typed as US keystrokes, so those are the keys a machine must have for it.
    public var keys: [Key] {
        switch self {
        case .press(let keystroke): keystroke.modifiers.map(\.key) + [keystroke.key]
        case .keyDown(let key), .keyUp(let key): [key]
        case .type(let text): ((try? USKeyboardLayout.keystrokes(typing: text)) ?? []).flatMap { Self.press($0).keys }
        case .keystrokes(let runs): runs.flatMap { $0.modifiers + $0.keys }
        case .click(_, _, _, let modifiers), .drag(_, _, let modifiers), .scroll(_, _, _, let modifiers):
            modifiers.map(\.key)
        case .paste, .move, .buttonDown, .buttonUp: []
        }
    }

    public var leavesInputDown: Bool {
        switch self {
        case .keyDown, .buttonDown: true
        default: false
        }
    }

    // Pointer actions keep to the epoch of the frame their points come from, and none goes while the display is
    // between two sizes; keys and text land where the focus is, at any size (ADR-0108). `shown` is the frame's display,
    // the first point's: a frame is of one display, so a call that names one keeps its points there, but for a drag
    // that leaves it (ADR-0226).
    public static func check(_ actions: [InputAction], against frame: FrameID?, shown: DisplayState) throws {
        guard let frame, let display = frameDisplay(of: actions) else { return }
        for action in actions {
            let points = if case .drag(let path, _, _) = action { Array(path.prefix(1)) } else { action.points }
            if let other = points.first(where: { $0.display != display }) {
                throw InputError.frameOfAnotherDisplay(frame, frameDisplay: display, point: other)
            }
        }
        try shown.check(pointerFrom: frame)
    }

    // The display a call's frame is checked against: its first point's.
    public static func frameDisplay(of actions: [InputAction]) -> Int? {
        actions.lazy.compactMap(\.points.first).first?.display
    }
}

extension [InputAction] {
    // The actions' own names, which a signpost may carry: never a key's text or a point.
    public var caseNames: String {
        map { Mirror(reflecting: $0).children.first?.label ?? "action" }.joined(separator: ",")
    }
}

// Who sent input to a machine. osmatesd names each client's session when it accepts it; a client never names itself,
// so one cannot let go of another's keys (ADR-0074).
public enum InputCaller: Hashable, Codable, Sendable {
    // A connection of the person's app or command line.
    case client(UUID)
    // An agent's session, across every connection it opens (ADR-0143, ADR-0150).
    case agent(AgentSessionID)
    // The machine's window: the person's keys on the engine and Send Keys.
    case window
    // OSMates' own presses: signing in and a macOS set-up's typing.
    case osmatesd
    // A view of the machine on a paired Mac, one caller each, named by the worker when it opens (ADR-0174).
    case view(UUID)

    // The person's own hands: the window and views, whose input takes control from an agent (ADR-0085).
    public var isPerson: Bool {
        switch self {
        case .window, .view: true
        case .client, .agent, .osmatesd: false
        }
    }
}

public struct KeyTransition: Hashable, Sendable, CustomStringConvertible {
    public var key: Key
    public var isDown: Bool

    public init(_ key: Key, isDown: Bool) {
        self.key = key
        self.isDown = isDown
    }

    public static func down(_ key: Key) -> KeyTransition { KeyTransition(key, isDown: true) }
    public static func up(_ key: Key) -> KeyTransition { KeyTransition(key, isDown: false) }

    public var action: InputAction { isDown ? .keyDown(key) : .keyUp(key) }

    public var description: String { "\(key.rawValue)\(isDown ? "↓" : "↑")" }
}

// Keys and buttons down in the guest, in the order they go up: keys before the modifiers held with them, then buttons.
public struct HeldInput: Hashable, Sendable {
    public var keys: [Key]
    public var buttons: [MouseButton]

    public init(keys: [Key] = [], buttons: [MouseButton] = []) {
        self.keys = keys
        self.buttons = buttons
    }

    public var isEmpty: Bool { keys.isEmpty && buttons.isEmpty }

    // Only a key or a button down stays down after its action; the others let go of what they press.
    public mutating func note(_ action: InputAction) {
        switch action {
        case .keyDown(let key) where !keys.contains(key):
            keys.insert(key, at: 0)
        case .keyUp(let key):
            keys.removeAll { $0 == key }
        case .buttonDown(let button, _) where !buttons.contains(button):
            buttons.append(button)
        case .buttonUp(let button, _):
            buttons.removeAll { $0 == button }
        default:
            break
        }
    }

    public func releases(at point: DisplayPoint) -> [InputAction] {
        keys.map(InputAction.keyUp) + buttons.map { .buttonUp($0, at: point) }
    }
}

// What callers' actions left down in the guest, and which callers hold each key and button. The guest has one of each,
// so a release from any caller lifts it for all (ADR-0074).
public struct CallersHeldInput: Hashable, Sendable {
    private var held = HeldInput()
    private var keyHolders: [Key: Set<InputCaller>] = [:]
    private var buttonHolders: [MouseButton: Set<InputCaller>] = [:]

    public init() {}

    public var isEmpty: Bool { held.isEmpty }

    public mutating func note(_ action: InputAction, by caller: InputCaller) {
        held.note(action)
        switch action {
        case .keyDown(let key): keyHolders[key, default: []].insert(caller)
        case .keyUp(let key): keyHolders[key] = nil
        case .buttonDown(let button, _): buttonHolders[button, default: []].insert(caller)
        case .buttonUp(let button, _): buttonHolders[button] = nil
        default: break
        }
    }

    public func keys(heldBy caller: InputCaller) -> [Key] {
        held.keys.filter { keyHolders[$0]?.contains(caller) == true }
    }

    // What only `caller` held, which goes up; what another caller holds too stays down for it.
    public mutating func end(_ caller: InputCaller) -> HeldInput {
        let order = held
        let keys = order.keys.filter { Self.drop(caller, from: &keyHolders[$0]) }
        let buttons = order.buttons.filter { Self.drop(caller, from: &buttonHolders[$0]) }
        held.keys.removeAll(where: keys.contains)
        held.buttons.removeAll(where: buttons.contains)
        return HeldInput(keys: keys, buttons: buttons)
    }

    // Every caller's but what only person callers hold, the window and views, each of which lets go at its own end.
    public mutating func endAll() -> HeldInput {
        let ended = HeldInput(
            keys: held.keys.filter { !Self.onlyPeople(keyHolders[$0]) },
            buttons: held.buttons.filter { !Self.onlyPeople(buttonHolders[$0]) })
        held.keys.removeAll(where: ended.keys.contains)
        held.buttons.removeAll(where: ended.buttons.contains)
        keyHolders = keyHolders.filter { Self.onlyPeople($0.value) }
        buttonHolders = buttonHolders.filter { Self.onlyPeople($0.value) }
        return ended
    }

    // A caller lets go of one button it holds; true when no other caller holds it, so it goes up.
    public mutating func end(_ button: MouseButton, by caller: InputCaller) -> Bool {
        guard Self.drop(caller, from: &buttonHolders[button]) else { return false }
        held.buttons.removeAll { $0 == button }
        return true
    }

    public func holds(_ button: MouseButton, by caller: InputCaller) -> Bool {
        buttonHolders[button]?.contains(caller) == true
    }

    private static func onlyPeople(_ holders: Set<InputCaller>?) -> Bool {
        guard let holders, !holders.isEmpty else { return false }
        return holders.allSatisfy(\.isPerson)
    }

    // True when the caller was the last to hold it.
    private static func drop(_ caller: InputCaller, from holders: inout Set<InputCaller>?) -> Bool {
        guard holders?.remove(caller) != nil else { return false }
        guard holders?.isEmpty == true else { return false }
        holders = nil
        return true
    }
}

public enum MouseButton: String, Codable, Hashable, Sendable, CaseIterable {
    case left, right, middle, back, forward
}

public enum KeyModifier: String, Codable, Hashable, Sendable, CaseIterable {
    case shift, control, option, command

    // The left-hand key, which a modifier means in a combination.
    public var key: Key {
        switch self {
        case .shift: .shift
        case .control: .control
        case .option: .option
        case .command: .command
        }
    }
}

// A key press with the modifiers held during it, such as Shift-A or Command-Q.
public struct Keystroke: Codable, Hashable, Sendable, CustomStringConvertible {
    public var key: Key
    public var modifiers: Set<KeyModifier>

    public init(_ key: Key, modifiers: Set<KeyModifier> = []) {
        self.key = key
        self.modifiers = modifiers
    }

    // Parses a key combination written as keys joined by "+", such as "return", "shift+a", "ctrl+alt+delete" or
    // "CTRL+ENTER", in the spellings of xdotool, browsers and the computer-use tools of Anthropic, OpenAI and
    // Google. Every key but the last is a modifier.
    public init?(_ text: String) {
        let parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.last, let key = Key(name: last) else { return nil }
        var modifiers = Set<KeyModifier>()
        for name in parts.dropLast() {
            guard let modifier = Key(name: name)?.modifier, modifiers.insert(modifier).inserted else { return nil }
        }
        guard key.modifier.map({ !modifiers.contains($0) }) ?? true else { return nil }
        self.init(key, modifiers: modifiers)
    }

    // Keys pressed together, such as ["CTRL", "C"]: modifiers and at most one other key, or modifiers alone.
    public init?(keys names: [String]) {
        var keys = names.compactMap(Key.init(name:))
        guard !keys.isEmpty, keys.count == names.count else { return nil }
        let key = keys.remove(at: keys.lastIndex { $0.modifier == nil } ?? keys.count - 1)
        let modifiers = keys.compactMap(\.modifier)
        guard modifiers.count == keys.count, Set(modifiers).count == modifiers.count,
            key.modifier.map({ !modifiers.contains($0) }) ?? true
        else { return nil }
        self.init(key, modifiers: Set(modifiers))
    }

    public var description: String {
        (KeyModifier.allCases.filter(modifiers.contains).map(\.rawValue) + [key.rawValue]).joined(separator: "+")
    }
}

// A key on a full-size PC keyboard, named by what is printed on a US one without Shift. The four modifiers are
// the left-hand keys; Command is the key Windows calls the Windows key and Linux the Super key. Keys a US keyboard
// lacks take their W3C UI Events code, by place: intl-backslash is the ISO key next to left Shift.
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
    case insert
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16, f17, f18, f19, f20, f21, f22, f23, f24
    case shift, control, option, command
    case rightShift = "right-shift"
    case rightControl = "right-control"
    case rightOption = "right-option"
    case rightCommand = "right-command"
    case capsLock = "caps-lock"
    case numLock = "num-lock"
    case scrollLock = "scroll-lock"
    case printScreen = "print-screen"
    case pause
    case menu
    case keypad0 = "keypad-0"
    case keypad1 = "keypad-1"
    case keypad2 = "keypad-2"
    case keypad3 = "keypad-3"
    case keypad4 = "keypad-4"
    case keypad5 = "keypad-5"
    case keypad6 = "keypad-6"
    case keypad7 = "keypad-7"
    case keypad8 = "keypad-8"
    case keypad9 = "keypad-9"
    case keypadDecimal = "keypad-decimal"
    case keypadDivide = "keypad-divide"
    case keypadMultiply = "keypad-multiply"
    case keypadMinus = "keypad-minus"
    case keypadPlus = "keypad-plus"
    case keypadEnter = "keypad-enter"
    case keypadEqual = "keypad-equal"
    case intlBackslash = "intl-backslash"
    // ろ on a Japanese keyboard, ¥ beside Backspace, and the keypad's comma.
    case intlRo = "intl-ro"
    case intlYen = "intl-yen"
    case keypadComma = "keypad-comma"
    // かな and 英数 on a Mac's Japanese keyboard, which Windows takes as IME on and off; 한/영 and 한자 on a Korean one.
    case lang1, lang2
    // カタカナ/ひらがな, 変換 and 無変換 on a PC's Japanese keyboard.
    case kanaMode = "kana-mode"
    case convert
    case nonConvert = "non-convert"

    // Looks a key up by its name in any letter case, accepting the spellings of xdotool and X keysyms (Return,
    // BackSpace, Page_Up, Super_L, KP_Enter), of browsers and OpenAI's computer tool (ENTER, ARROWLEFT, CTRL, META)
    // and of other tools (cmd, win, opt, del, esc).
    public init?(name: String) {
        let folded = name.lowercased()
        guard let key = Key(rawValue: folded) ?? Self.aliases[folded.replacingOccurrences(of: "_", with: "")] else {
            return nil
        }
        self = key
    }

    public var modifier: KeyModifier? {
        switch self {
        case .shift, .rightShift: .shift
        case .control, .rightControl: .control
        case .option, .rightOption: .option
        case .command, .rightCommand: .command
        default: nil
        }
    }

    private static let aliases: [String: Key] = {
        var aliases: [String: Key] = [
            "enter": .return, "kpenter": .keypadEnter, "linefeed": .return, "esc": .escape, "backspace": .delete,
            "back": .delete, "del": .forwardDelete, "forwarddelete": .forwardDelete, "ins": .insert,
            "pageup": .pageUp, "pgup": .pageUp, "prior": .pageUp, "pagedown": .pageDown, "pgdn": .pageDown,
            "next": .pageDown, "arrowleft": .left, "arrowright": .right, "arrowup": .up, "arrowdown": .down,
            "leftarrow": .left, "rightarrow": .right, "uparrow": .up, "downarrow": .down,
            "shiftl": .shift, "lshift": .shift, "leftshift": .shift, "shiftr": .rightShift, "rshift": .rightShift,
            "ctrl": .control, "ctl": .control, "controll": .control, "ctrll": .control, "lctrl": .control,
            "leftcontrol": .control, "controlr": .rightControl, "ctrlr": .rightControl, "rctrl": .rightControl,
            "alt": .option, "opt": .option, "altl": .option, "lalt": .option, "leftalt": .option, "leftoption": .option,
            "altr": .rightOption, "ralt": .rightOption, "altgr": .rightOption, "rightalt": .rightOption,
            "cmd": .command, "meta": .command, "super": .command, "win": .command, "windows": .command,
            "os": .command, "superl": .command, "metal": .command, "lcmd": .command, "leftcommand": .command,
            "leftmeta": .command, "leftsuper": .command, "leftwindows": .command, "superr": .rightCommand,
            "metar": .rightCommand, "rcmd": .rightCommand, "rightmeta": .rightCommand, "rightsuper": .rightCommand,
            "rightwindows": .rightCommand, "capslock": .capsLock, "caps": .capsLock, "numlock": .numLock,
            "scrolllock": .scrollLock, "print": .printScreen, "printscreen": .printScreen, "prtsc": .printScreen,
            "sysreq": .printScreen, "break": .pause, "contextmenu": .menu, "apps": .menu, "application": .menu,
            "spacebar": .space,
            "kpdecimal": .keypadDecimal, "kpdivide": .keypadDivide, "kpmultiply": .keypadMultiply,
            "kpsubtract": .keypadMinus, "kpadd": .keypadPlus, "kpequal": .keypadEqual,
            "minus": .minus, "equal": .equal, "equals": .equal, "bracketleft": .leftBracket,
            "bracketright": .rightBracket, "semicolon": .semicolon, "apostrophe": .quote, "quote": .quote,
            "grave": .grave, "backquote": .grave, "comma": .comma, "period": .period, "slash": .slash,
            "backslash": .backslash,
            // W3C's note: Backquote is 半角/全角 on a Japanese keyboard. No "kana": it is lang1 on a Mac and
            // kana-mode on a PC.
            "zenkakuhankaku": .grave, "nonusbackslash": .intlBackslash, "102nd": .intlBackslash, "yen": .intlYen,
            "ro": .intlRo, "numpadcomma": .keypadComma, "kpcomma": .keypadComma, "imeon": .lang1, "hangul": .lang1,
            "hangulmode": .lang1, "eisu": .lang2, "eisutoggle": .lang2, "imeoff": .lang2, "hanja": .lang2,
            "hanjamode": .lang2, "katakanahiragana": .kanaMode, "hiraganakatakana": .kanaMode, "henkan": .convert,
            "henkanmode": .convert, "muhenkan": .nonConvert,
        ]
        for digit in 0...9 {
            aliases["kp\(digit)"] = Key(rawValue: "keypad-\(digit)")
            aliases["numpad\(digit)"] = Key(rawValue: "keypad-\(digit)")
        }
        // Names with their hyphens left out, such as "pageup" and "rightshift".
        for key in Key.allCases where key.rawValue.contains("-") && key.rawValue.count > 1 {
            aliases[key.rawValue.replacingOccurrences(of: "-", with: "")] = key
        }
        return aliases
    }()
}

// How text maps to keystrokes on a US keyboard layout: Linux and macOS guests', and Windows' when its agent reports no
// layout and it was installed with US. `InputAction.paste` needs no layout.
public enum USKeyboardLayout {
    public static func keystrokes(typing text: String) throws -> [Keystroke] {
        try text.map { character in
            guard let keystroke = keystrokes[character] else { throw InputError.unsupportedCharacter(character) }
            return keystroke
        }
    }

    public static func canType(_ text: String) -> Bool {
        text.allSatisfy { keystrokes[$0] != nil }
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
    case shortDragPath
    case invalidScroll
    case unpastableText
    // The machine's keyboard has no such key, as Apple's virtual keyboard lacks Print Screen.
    case unsupportedKey(Key)
    case unsupportedButton(MouseButton)
    case typingTooLong(Duration)
    // The typing fits, but not with the time the agent's pointer may take to reach its targets (ADR-0085).
    case callTooLong(typing: Duration, approach: Duration)
    // The engine's guest took keys so slowly that the request's keyboard budget ran out (ADR-0066).
    case keysTakenTooSlowly(pressed: Int, of: Int)
    // The display left the frame's epoch, or is between two sizes, with the size it shows (ADR-0108).
    case frameOutdated(FrameID, width: Int, height: Int, isResizing: Bool)
    // A run that holds a key other than a modifier, or holds nothing but modifiers.
    case invalidKeystrokes
    // A view's input reached the machine past its 10 seconds, or after its view ended, so it went no further (ADR-0174).
    case inputExpired
    // A point on a display the machine does not show now: not connected, or not set up by the guest yet (ADR-0226).
    case displayNotShown(Int)
    // A point on a display after the first before the guest agent reported the desktop's layout (ADR-0226).
    case displayLayoutUnknown(Int)
    // A frame is of the display of the call's first point, and another point is elsewhere (ADR-0226).
    case frameOfAnotherDisplay(FrameID, frameDisplay: Int, point: DisplayPoint)
}

extension InputError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unsupportedCharacter(let character):
            "\"\(character)\" cannot be typed on a US keyboard layout; paste it instead."
        case .pointOutsideDisplay(let point, let width, let height):
            "\(point) is outside the \(width) x \(height) display."
        case .unsupportedClickCount(let count):
            "A click count of \(count) is not supported; use \(InputAction.clickCounts)."
        case .shortDragPath:
            "A drag needs at least two points."
        case .invalidScroll:
            "A scroll moves at most \(Int(InputAction.maximumNotches)) notches each way."
        case .unpastableText:
            "Paste needs text without NUL characters."
        case .unsupportedKey(let key):
            "This machine's keyboard has no \(key.rawValue) key."
        case .unsupportedButton(let button):
            "This machine's pointing device has no \(button.rawValue) button."
        case .typingTooLong(let duration):
            "Typing this takes \(duration.secondsText) s at the keyboard's pace, more than the "
                + "\(InputAction.maximumTypingDuration.secondsText) s a request or a call may type. Paste it, write it "
                + "to a file, or type it in parts with keys."
        case .callTooLong(let typing, let approach):
            "Typing this takes \(typing.secondsText) s at the keyboard's pace, and the agent's pointer may take "
                + "\(approach.secondsText) s more to reach its targets: more than the "
                + "\(InputAction.maximumTypingDuration.secondsText) s a call may take. Send the pointer actions in a call "
                + "of their own, or paste the text."
        case .keysTakenTooSlowly(let pressed, let presses):
            "The guest took keys more slowly than the keyboard's pace; \(pressed) of \(presses) key presses went "
                + "before typing stopped."
        case .frameOutdated(let frame, _, _, true):
            "The display is changing size, so points read from frame \(frame) may land elsewhere."
        case .invalidKeystrokes:
            "Keystrokes hold only modifier keys around other keys."
        case .inputExpired:
            "The input came more than 10 seconds after it was made, or after its view ended, so it was not sent."
        case .displayNotShown(let display):
            "Display \(display) isn't shown now: it isn't connected, or the guest hasn't set it up yet."
        case .displayLayoutUnknown(let display):
            "Display \(display + 1) takes the pointer once the guest agent reports the desktop's layout."
        case .frameOfAnotherDisplay(let frame, let frameDisplay, let point):
            "Frame \(frame) is of display \(frameDisplay), and \(point) is on another; send that point without the "
                + "frame, or with one of its own display."
        case .frameOutdated(let frame, let width, let height, false):
            "The display has shown another size since frame \(frame), or the machine started again; it shows "
                + "\(width) x \(height) now."
        }
    }
}

extension Duration {
    var secondsText: String {
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        var text = String(format: "%.2f", seconds)
        while text.hasSuffix("0") {
            text.removeLast()
        }
        if text.hasSuffix(".") {
            text.removeLast()
        }
        return text
    }
}
