// Characters in a row that take the same modifiers, which are pressed once around their keys, as a person holds Shift
// for capitals (ADR-0066).
public struct KeystrokeRun: Hashable, Sendable {
    public var modifiers: Set<KeyModifier>
    public var keys: [Key]

    public init(modifiers: Set<KeyModifier> = [], keys: [Key]) {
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
            if let last = runs.last, last.modifiers == keystroke.modifiers {
                runs[runs.count - 1].keys.append(keystroke.key)
            } else {
                runs.append(KeystrokeRun(modifiers: keystroke.modifiers, keys: [keystroke.key]))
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
    // pressed again; text that a US layout cannot type counts nothing, as validate() refuses it.
    public static func typingDuration(of actions: [InputAction]) -> Duration {
        keyInterval * actions.reduce(0) { $0 + $1.keyChanges }
    }

    // How long the engine's keyboard may wait for the guest to take a request's keys, a port's wake and the waits for a
    // guest that stopped taking them included.
    public static func keyboardBudget(of actions: [InputAction]) -> Duration {
        typingDuration(of: actions) * 5 / 4 + .seconds(2)
    }

    // How long osmatesd waits for a worker to perform the actions: their keyboard budget, 45 s for each paste, which
    // waits for the agent and its clipboard, a second for each other action, the pointer's approach, a key interval
    // for each wheel report, and 30 s more (ADR-0071, ADR-0113).
    public static func answerBound(_ actions: [InputAction]) -> Duration {
        let pastes = actions.filter { if case .paste = $0 { true } else { false } }.count
        return .seconds(30) + keyboardBudget(of: actions) + .seconds(45) * pastes + .seconds(1)
            * (actions.count - pastes) + approach(of: actions) + keyInterval * wheelReports(of: actions)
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

    // Types what a US layout can type within the bound together with the actions after it, and pastes the rest.
    public static func typedOrPasted(_ text: String, then following: [InputAction] = []) -> InputAction {
        let actions = [.type(text)] + following
        guard USKeyboardLayout.canType(text),
            typingDuration(of: actions) + approach(of: actions) <= maximumTypingDuration
        else { return .paste(text) }
        return .type(text)
    }

    public static func typingParts(of text: String) throws -> [String] {
        let limit = Int(maximumTypingDuration / keyInterval)
        var characters = text[...]
        var parts: [String] = []
        var part = ""
        var changes = 0
        for run in try USKeyboardLayout.runs(typing: text) {
            // A part that starts within a run presses the run's modifiers again.
            var piece = KeystrokeRun(modifiers: run.modifiers, keys: [])
            for key in run.keys {
                piece.keys.append(key)
                if !part.isEmpty, changes + piece.keyChanges > limit {
                    parts.append(part)
                    (part, changes) = ("", 0)
                    piece.keys = [key]
                }
                part.append(characters.removeFirst())
            }
            changes += piece.keyChanges
        }
        if !part.isEmpty {
            parts.append(part)
        }
        return parts
    }

    private var keyChanges: Int {
        switch self {
        case .press(let keystroke):
            KeystrokeRun(modifiers: keystroke.modifiers, keys: [keystroke.key]).keyChanges
        case .keyDown, .keyUp:
            1
        case .type(let text):
            ((try? USKeyboardLayout.runs(typing: text)) ?? []).reduce(0) { $0 + $1.keyChanges }
        case .paste:
            4
        case .click(_, _, _, let modifiers), .drag(_, _, let modifiers), .scroll(_, _, _, let modifiers):
            2 * modifiers.count
        case .move, .buttonDown, .buttonUp:
            0
        }
    }
}
