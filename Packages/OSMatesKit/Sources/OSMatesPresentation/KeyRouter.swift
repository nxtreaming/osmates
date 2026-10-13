import Foundation
import OSMatesDomain

// Command waits for the next event, so ⌘V can stay the Mac's paste and ⌘Tab leaves no lone Windows key (ADR-0048).
public struct KeyRouter<Token> {
    public enum Event: Hashable, Sendable {
        case keyDown(code: UInt16, isRepeat: Bool)
        case keyUp(code: UInt16)
        // A modifier, Caps Lock or fn changed, and whether its key is now down.
        case modifier(code: UInt16, isDown: Bool)
        // A button or a scroll over the display.
        case pointer
    }

    public enum Step {
        // To the guest, through the display's responder methods.
        case guest(Token)
        // A release made for the guest: AppKit did not deliver it, or its event tells of modifiers gone since.
        case lift(code: UInt16)
        // To the main menu's key equivalents.
        case menus(Token)
        // The pointer event goes on as AppKit dispatches it.
        case pointer
    }

    public struct Outcome {
        public var steps: [Step]
        public var releasesKeyboard: Bool

        init(_ steps: [Step] = [], releasesKeyboard: Bool = false) {
            self.steps = steps
            self.releasesKeyboard = releasesKeyboard
        }
    }

    // Windows and Linux open a menu or an overview on a lone Windows or Super tap; macOS does nothing on Command alone.
    public var holdsCommand: Bool
    // ⌘V is Edit > Paste while the machine's clipboard carries to the guest (ADR-0045).
    public var pasteIsTheMacs: Bool
    // False while VoiceOver runs.
    public var watchesReleaseChord: Bool

    private var heldBack: [(event: Event, token: Token)] = []
    // ⌘V went to the menus while Command was held back, which then goes nowhere.
    private var commandTookPaste = false
    private var guestKeys: Set<UInt16> = []
    private var guestModifiers: Set<UInt16> = []
    private var menuKeys: Set<UInt16> = []
    // Keys the guest got while Command was down there: AppKit may not deliver their release.
    private var pressedWithCommand: Set<UInt16> = []
    private var chord = Chord()
    // Windows shows its menus' key tips when Alt goes up before Control, so a whole chord's Option goes up after it.
    private var optionRelease: (code: UInt16, token: Token)?

    public init(holdsCommand: Bool, pasteIsTheMacs: Bool = false, watchesReleaseChord: Bool = true) {
        self.holdsCommand = holdsCommand
        self.pasteIsTheMacs = pasteIsTheMacs
        self.watchesReleaseChord = watchesReleaseChord
    }

    // The keys and modifiers the guest has down that the person pressed, which it lets go of when capture ends.
    public var heldInGuest: [UInt16] {
        guestKeys.sorted() + guestModifiers.sorted()
    }

    public mutating func route(_ event: Event, _ token: Token) -> Outcome {
        guard let release = optionRelease, !Self.isControlRelease(event) else { return routed(event, token) }
        optionRelease = nil
        guestModifiers.remove(release.code)
        let outcome = routed(event, token)
        return Outcome([.guest(release.token)] + outcome.steps, releasesKeyboard: outcome.releasesKeyboard)
    }

    private static func isControlRelease(_ event: Event) -> Bool {
        guard case .modifier(let code, false) = event else { return false }
        return MacKeyCodes.key(for: code)?.modifier == .control
    }

    private mutating func routed(_ event: Event, _ token: Token) -> Outcome {
        switch event {
        case .keyDown(let code, let isRepeat):
            return keyDown(code, isRepeat: isRepeat, token)
        case .keyUp(let code):
            return keyUp(code, token)
        case .modifier(let code, let isDown):
            guard let modifier = MacKeyCodes.key(for: code)?.modifier else {
                chord.interrupt()
                return Outcome(flushHeldBack() + [.guest(token)])
            }
            return isDown ? modifierDown(code, modifier, event, token) : modifierUp(code, modifier, event, token)
        case .pointer:
            chord.interrupt()
            return Outcome(flushHeldBack() + [.pointer])
        }
    }

    // What the guest has down goes up there; what was held back never reaches it.
    public mutating func captureEnded() -> [UInt16] {
        let lifted = heldInGuest
        heldBack = []
        commandTookPaste = false
        guestKeys = []
        guestModifiers = []
        menuKeys = []
        pressedWithCommand = []
        chord = Chord()
        optionRelease = nil
        return lifted
    }

    private var commandIsDownInGuest: Bool {
        isDownInGuest(.command)
    }

    private func isDownInGuest(_ modifier: KeyModifier) -> Bool {
        guestModifiers.contains { MacKeyCodes.key(for: $0)?.modifier == modifier }
    }

    private var holdsOnlyCommand: Bool {
        heldBack.count == 1
    }

    private mutating func keyDown(_ code: UInt16, isRepeat: Bool, _ token: Token) -> Outcome {
        chord.interrupt()
        if pasteIsTheMacs, code == MacKeyCodes.code(of: .v), holdsOnlyCommand {
            if isRepeat { return Outcome() }
            commandTookPaste = true
            menuKeys.insert(code)
            return Outcome([.menus(token)])
        }
        // The guest repeats a key it holds itself.
        guard !isRepeat else { return Outcome() }
        var steps = flushHeldBack()
        // A ⌘V whose release never came: this press and its release are the guest's.
        menuKeys.remove(code)
        guestKeys.insert(code)
        if commandIsDownInGuest {
            pressedWithCommand.insert(code)
        }
        steps.append(.guest(token))
        return Outcome(steps)
    }

    private mutating func keyUp(_ code: UInt16, _ token: Token) -> Outcome {
        if menuKeys.remove(code) != nil { return Outcome() }
        guard guestKeys.remove(code) != nil else { return Outcome() }
        pressedWithCommand.remove(code)
        return Outcome([.guest(token)])
    }

    private mutating func modifierDown(_ code: UInt16, _ modifier: KeyModifier, _ event: Event, _ token: Token)
        -> Outcome
    {
        if !heldBack.isEmpty {
            chord.interrupt()
            heldBack.append((event, token))
            return Outcome()
        }
        if modifier == .command, holdsCommand, !commandIsDownInGuest {
            chord.interrupt()
            heldBack = [(event, token)]
            commandTookPaste = false
            return Outcome()
        }
        chord.down(code, modifier, othersDown: guestModifiers.contains { !Chord.isChordKey($0) })
        guestModifiers.insert(code)
        return Outcome([.guest(token)])
    }

    private mutating func modifierUp(_ code: UInt16, _ modifier: KeyModifier, _ event: Event, _ token: Token)
        -> Outcome
    {
        if let first = heldBack.first {
            guard case .modifier(let held, true) = first.event, held == code else {
                heldBack.append((event, token))
                return Outcome()
            }
            if commandTookPaste {
                heldBack = []
                commandTookPaste = false
                return Outcome()
            }
            // A lone tap, with whatever it held back behind it.
            var steps = flushHeldBack()
            guestModifiers.remove(code)
            steps.append(.guest(token))
            return Outcome(steps)
        }
        guard guestModifiers.contains(code) else { return Outcome() }
        if modifier == .option, chord.isWhole, isDownInGuest(.control) {
            _ = chord.up(code)
            optionRelease = (code, token)
            return Outcome()
        }
        guestModifiers.remove(code)
        var steps: [Step] = []
        if modifier == .command, !commandIsDownInGuest {
            for key in pressedWithCommand.sorted() where guestKeys.remove(key) != nil {
                steps.append(.lift(code: key))
            }
            pressedWithCommand = []
        }
        steps.append(.guest(token))
        if modifier == .control, !isDownInGuest(.control), let release = optionRelease {
            optionRelease = nil
            guestModifiers.remove(release.code)
            steps.append(.lift(code: release.code))
        }
        let releases = chord.up(code) && watchesReleaseChord
        return Outcome(steps, releasesKeyboard: releases)
    }

    private mutating func flushHeldBack() -> [Step] {
        let flushed = heldBack
        heldBack = []
        commandTookPaste = false
        return flushed.map { held in
            if case .modifier(let code, let isDown) = held.event {
                if isDown { guestModifiers.insert(code) } else { guestModifiers.remove(code) }
            }
            return .guest(held.token)
        }
    }
}

// Control and Option, either side, pressed and let go with nothing between.
private struct Chord {
    private var down: Set<UInt16> = []
    private var hasControl = false
    private var hasOption = false
    private var isSpoiled = false

    static func isChordKey(_ code: UInt16) -> Bool {
        let modifier = MacKeyCodes.key(for: code)?.modifier
        return modifier == .control || modifier == .option
    }

    mutating func down(_ code: UInt16, _ modifier: KeyModifier, othersDown: Bool) {
        guard modifier == .control || modifier == .option else {
            isSpoiled = true
            return
        }
        if down.isEmpty {
            hasControl = false
            hasOption = false
            isSpoiled = othersDown
        }
        down.insert(code)
        if modifier == .control { hasControl = true } else { hasOption = true }
    }

    // Control and Option went down with nothing between, so far.
    var isWhole: Bool {
        hasControl && hasOption && !isSpoiled
    }

    // True when the last of the chord's keys went up and the chord was whole.
    mutating func up(_ code: UInt16) -> Bool {
        guard down.remove(code) != nil, down.isEmpty else { return false }
        defer { self = Chord() }
        return hasControl && hasOption && !isSpoiled
    }

    mutating func interrupt() {
        isSpoiled = true
    }
}
