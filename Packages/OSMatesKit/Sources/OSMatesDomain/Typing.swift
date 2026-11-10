// Characters in a row that take the same modifier keys, which are pressed once, in order, around their keys, as a
// person holds Shift for capitals (ADR-0066), or Left Control and Right Alt for AltGr (ADR-0115).
public struct KeystrokeRun: Codable, Hashable, Sendable {
    public var modifiers: [Key]
    public var keys: [Key]

    public init(modifiers: [Key] = [], keys: [Key]) {
        self.modifiers = modifiers
        self.keys = keys
    }

    public var keyChanges: Int {
        2 * modifiers.count + 2 * keys.count
    }
}

extension USKeyboardLayout {
    public static func runs(typing text: String) throws -> [KeystrokeRun] {
        var runs: [KeystrokeRun] = []
        for keystroke in try keystrokes(typing: text) {
            let modifiers = KeyModifier.allCases.filter(keystroke.modifiers.contains).map(\.key)
            if let last = runs.last, last.modifiers == modifiers {
                runs[runs.count - 1].keys.append(keystroke.key)
            } else {
                runs.append(KeystrokeRun(modifiers: modifiers, keys: [keystroke.key]))
            }
        }
        return runs
    }
}

// The keyboard's pace and how long a request may type (ADR-0066).
extension InputAction {
    // The keyboard's state, a modifier or a key going down or up, changes once an interval.
    public static let keyInterval = Duration.milliseconds(10)
    // ADR-0031's 30 s, counted at the pace: on the engine a guest slow to take keys stretches a call to its budget.
    public static let maximumTypingDuration = Duration.seconds(30)

    // The changes the keyboard makes for the actions, at the pace. A modifier a caller already holds is counted as
    // pressed again. Text counts as a US layout types it, and 6 changes for each character US lacks, a layout's
    // AltGr or Shift with AltGr: an estimate the worker checks against the guest's layout (ADR-0115).
    public static func typingDuration(of actions: [InputAction]) -> Duration {
        keyInterval * actions.reduce(0) { $0 + $1.keyChanges }
    }

    public static let changesForAnotherCharacter = 6

    public static func estimatedKeyChanges(typing text: String) -> Int {
        var estimate = TypingEstimate()
        for character in text {
            estimate.add(character)
        }
        return estimate.changes
    }

    // How long the worker waits for a Windows guest's layout before it takes the input turn, and for its own sign-in
    // right after a start (ADR-0115).
    public static let layoutWait = Duration.seconds(2)
    public static let signInLayoutWait = Duration.seconds(15)

    // Text, or a letter or digit held with Control, Option or Command, its own, an earlier key down's or the caller's
    // in `holding`, which the worker maps on a Windows guest's layout, and on a macOS guest's with the paste shortcut
    // (ADR-0125).
    public static func needsGuestLayout(
        _ actions: [InputAction], holding: Set<KeyModifier> = [], pasting: Bool = false
    ) -> Bool {
        var held = holding
        for action in actions {
            switch action {
            case .type:
                return true
            case .press(let keystroke):
                if keystroke.key.isLetterOrDigit,
                    !keystroke.modifiers.union(held).isDisjoint(with: [.control, .option, .command])
                {
                    return true
                }
            case .keyDown(let key):
                if let modifier = key.modifier {
                    held.insert(modifier)
                } else if key.isLetterOrDigit {
                    return true
                }
            case .keyUp(let key):
                if let modifier = key.modifier {
                    held.remove(modifier)
                } else if key.isLetterOrDigit {
                    return true
                }
            case .paste:
                if pasting { return true }
            default:
                break
            }
        }
        return false
    }

    // How long the engine's keyboard may wait for the guest to take a request's keys, a port's wake and the waits for a
    // guest that stopped taking them included.
    public static func keyboardBudget(of actions: [InputAction]) -> Duration {
        typingDuration(of: actions) * 5 / 4 + .seconds(2)
    }

    // How long osmatesd waits for a worker to perform the actions: their keyboard budget, 45 s for each paste, which
    // waits for the agent and its clipboard, a second for each other action, the pointer's approach, a key interval
    // for each wheel report, and 30 s more (ADR-0071, ADR-0113).
    // On a Windows guest whose layout the worker asks for, the text's typing counts as the most a request types,
    // whatever the estimate, plus the wait for the layout (ADR-0115).
    public static func answerBound(_ actions: [InputAction], typesOnGuestLayout: Bool = false) -> Duration {
        let pastes = actions.filter { if case .paste = $0 { true } else { false } }.count
        var keyboard = keyboardBudget(of: actions)
        if typesOnGuestLayout, needsGuestLayout(actions) {
            let others = actions.filter { if case .type = $0 { false } else { true } }
            keyboard = keyboardBudget(of: others) + maximumTypingDuration * 5 / 4 + signInLayoutWait
        }
        return .seconds(30) + keyboard + .seconds(45) * pastes + .seconds(1) * (actions.count - pastes)
            + approach(of: actions) + keyInterval * wheelReports(of: actions)
    }

    // The wheel reports a request can make at the finest unit, one a notch of each scroll's larger axis, rounded up.
    // They are not paced and the 30 s do not count them, as a drag's moves (ADR-0066).
    public static func wheelReports(of actions: [InputAction]) -> Int {
        actions.reduce(0) { count, action in
            guard case .scroll(_, let deltaX, let deltaY, _) = action else { return count }
            let notches = max(abs(deltaX), abs(deltaY))
            return count + (notches.isFinite ? Int(min(notches, maximumNotches).rounded(.up)) : 0)
        }
    }

    // While a person watches the machine's window, an agent's pointer action waits for the agent's pointer to reach
    // its target, at most `approachLimit`; a caller's waits within any `maximumTypingDuration` add up to at most
    // `approachBudget`, which a request or a call that moves the pointer counts within the bound (ADR-0085).
    public static let approachLimit = Duration.seconds(1)
    public static let approachBudget = Duration.seconds(3)

    public static func approach(of actions: [InputAction]) -> Duration {
        actions.contains { !$0.points.isEmpty } ? approachBudget : .zero
    }

    public static func validateTyping(_ actions: [InputAction]) throws {
        let duration = typingDuration(of: actions)
        guard duration <= maximumTypingDuration else { throw InputError.typingTooLong(duration) }
        let approach = approach(of: actions)
        guard duration + approach <= maximumTypingDuration else {
            throw InputError.callTooLong(typing: duration, approach: approach)
        }
    }

    // Types what fits the bound together with the actions after it by the estimate, and pastes the rest. The guest's
    // layout decides what types: a caller pastes what osmatesd or the worker refuses as not typeable (ADR-0115).
    public static func typedOrPasted(_ text: String, then following: [InputAction] = []) -> InputAction {
        let actions = [.type(text)] + following
        guard typingDuration(of: actions) + approach(of: actions) <= maximumTypingDuration else { return .paste(text) }
        return .type(text)
    }

    // Parts that each fit the bound by the estimate; a part starts again with what the one before it held.
    public static func typingParts(of text: String, limit: Int = Int(maximumTypingDuration / keyInterval)) -> [String] {
        var parts: [String] = []
        var part = ""
        var estimate = TypingEstimate()
        for character in text {
            var next = estimate
            next.add(character)
            if !part.isEmpty, next.changes > limit {
                parts.append(part)
                part = ""
                next = TypingEstimate()
                next.add(character)
            }
            part.append(character)
            estimate = next
        }
        if !part.isEmpty {
            parts.append(part)
        }
        return parts
    }

    // A part the worker refused as too long, in two.
    public static func halves(of text: String) -> [String] {
        guard text.count > 1 else { return [text] }
        let middle = text.index(text.startIndex, offsetBy: text.count / 2)
        return [String(text[..<middle]), String(text[middle...])]
    }

    private var keyChanges: Int {
        switch self {
        case .press(let keystroke):
            KeystrokeRun(modifiers: keystroke.modifiers.map(\.key), keys: [keystroke.key]).keyChanges
        case .keyDown, .keyUp:
            1
        case .type(let text):
            Self.estimatedKeyChanges(typing: text)
        case .keystrokes(let runs):
            runs.reduce(0) { $0 + $1.keyChanges }
        case .paste:
            4
        case .click(_, _, _, let modifiers), .drag(_, _, let modifiers), .scroll(_, _, _, let modifiers):
            2 * modifiers.count
        case .move, .buttonDown, .buttonUp:
            0
        }
    }
}

extension Key {
    public var isLetterOrDigit: Bool {
        rawValue.count == 1
            && rawValue.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }
}

// Why the worker typed nothing of a text (ADR-0115, ADR-0125).
public enum TypingRefusal: Error, Codable, Hashable, Sendable {
    // A character the layout types neither with one key nor, printable ASCII, as a dead key and Space; nil is US key
    // positions, on any system.
    case character(String, layout: TypingLayout?)
    // The same at the sign-in screen, without the character: agents never see the password (ADR-0034).
    case password(layout: TypingLayout?)
    // The guest cannot tell its layout, and Windows was installed with this keyboard first, or macOS set up with this
    // layout.
    case unknownLayout(installed: TypingLayout)
    // Longer than a request may type on that layout.
    case tooLong(Duration, layout: TypingLayout?)
    // A macOS account types through an input method or input mode, which turns keys into other text: the guest's
    // input source ID, escaped, which every surface marks as the guest's (ADR-0102).
    case inputMethod(String)
    // A macOS account types through a layout this Mac lacks, so OSMates cannot tell its keys: the guest's layout,
    // escaped, which every surface marks as the guest's.
    case layoutNotOnThisMac(String)
    // A macOS machine shows its login window, whose layout nothing reads, and its set-up chose this layout.
    case loginWindow(installed: String)
    // A Linux guest's layouts, as its agent read them from systemd-localed, are not US alone: the guest's, escaped,
    // which every surface marks as the guest's (ADR-0165).
    case linuxLayout(String)

    // Whether the refusal is about a macOS guest's layout or session.
    public var isMacOS: Bool {
        switch self {
        case .inputMethod, .layoutNotOnThisMac, .loginWindow: true
        case .linuxLayout: false
        case .character(_, let layout), .password(let layout), .tooLong(_, let layout): layout?.isMacOS == true
        case .unknownLayout(let installed): installed.isMacOS
        }
    }
}

// A guest's keyboard layout by its system's identifier, which OSMates checked or chose: Windows' KLID, Apple's
// layout ID, or a Linux machine's xkeyboard-config layouts, comma-separated (ADR-0115, ADR-0125, ADR-0165).
public enum TypingLayout: Codable, Hashable, Sendable {
    case windows(String)
    case macOS(String)
    case linux(String)

    public var id: String {
        switch self {
        case .windows(let id), .macOS(let id), .linux(let id): id
        }
    }

    public var isMacOS: Bool {
        if case .macOS = self { true } else { false }
    }
}

// Key changes as a US layout types text, a run's modifiers counted once, and 6 for any character it lacks.
struct TypingEstimate {
    private(set) var changes = 0
    private var held: Set<KeyModifier>?

    mutating func add(_ character: Character) {
        guard let keystroke = try? USKeyboardLayout.keystrokes(typing: String(character)).first else {
            changes += InputAction.changesForAnotherCharacter
            held = nil
            return
        }
        if held != keystroke.modifiers {
            changes += 2 * keystroke.modifiers.count
            held = keystroke.modifiers
        }
        changes += 2
    }
}
