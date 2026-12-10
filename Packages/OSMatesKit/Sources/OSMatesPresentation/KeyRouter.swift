import Foundation
import OSMatesDomain

// Command waits for the next event, which decides what it is in the guest: so ⌘V can stay the Mac's paste, ⌘Tab leaves
// no lone Windows key, and Mac Style makes ⌘C Ctrl+C (ADR-0048, ADR-0054). In Mac Style a lone Control waits too, so
// that Control-click is the Mac's secondary click (ADR-0113). Agents' input never comes here. While an agent drives the
// machine the router watches: it routes as before for itself, but nothing reaches the guest, and the first key that
// would have takes the machine from the agent (ADR-0085).
public struct KeyRouter<Token> {
    public enum Event: Hashable, Sendable {
        // `characters`, what the Mac's layout types for the key with Command alone: its key equivalents match by them,
        // so on AZERTY ⌘A, the key in Q's place, quits, and ⌃⌘P is found with Control down.
        case keyDown(Key, isRepeat: Bool, characters: String?)
        case keyUp(Key)
        // A modifier or Caps Lock changed, and whether its key is now down.
        case modifier(Key, isDown: Bool)
        // A key no Key names, such as fn.
        case unnamed
        // A button went down over the display, or the wheel turned there (nil).
        case pointer(MouseButton?)
        // A left press that `isSecondaryClick` made the right button's.
        case secondaryClick
        // The held pointer's mouse moved.
        case motion
        // An app window's host gave the key to its own menus, as it does ⌘Q and ⌘V, before the router saw it: Command
        // went with a key, and nothing reaches the guest (ADR-0249 point 11).
        case menusTook(Key)
    }

    public enum Step {
        // A key for the guest, with the person's own event when the transition is that event.
        case key(KeyTransition, Token?)
        // The person's event for a key no Key names, which only a macOS guest's view takes.
        case pass(Token)
        // To the main menu's key equivalents.
        case menus(Token)
        // The pointer event goes on as AppKit dispatches it.
        case pointer
    }

    public struct Outcome {
        public var steps: [Step]
        public var releasesKeyboard: Bool
        // A key, or a Command tap, that the guest gets or would get: the person's use of the window, which takes the
        // machine from an agent. Modifiers alone, a repeat, the release chord and what the menus take, such as ⌘V for
        // the Mac's paste, are not (ADR-0077 point 9).
        public var isTouch: Bool

        init(_ steps: [Step] = [], releasesKeyboard: Bool = false, isTouch: Bool = false) {
            self.steps = steps
            self.releasesKeyboard = releasesKeyboard
            self.isTouch = isTouch
        }
    }

    // Nil for a macOS guest, which gets Command at once and as it is.
    public var style: ShortcutProfile?
    // Q is Alt+F4 in Mac Style on Windows only: GNOME's and KDE's apps quit on Ctrl+Q.
    public var system: GuestOperatingSystem?
    // ⌘V is Edit > Paste while the machine's clipboard carries to the guest (ADR-0045).
    public var pasteIsTheMacs: Bool
    // ⌃⌘P is I/O > Capture Pointer, on windows that offer it (ADR-0113).
    public var capturePointerIsTheMacs = false
    // ⌃⌘A is View > Show Apps Only or Show Desktop, on machines that offer it (ADR-0249 point 2).
    public var appsOnlyIsTheMacs = false
    // While the window holds the pointer for the relative mouse, Control goes at once and mouse motion spoils the
    // chord, so a game's Ctrl and Alt while the player looks around do not release.
    public var pointerIsHeld = false
    // False while VoiceOver runs.
    public var watchesReleaseChord: Bool
    public private(set) var isWatching = false

    // The person's Command keys, in the order pressed, undecided until the next event decides what they are in the
    // guest: `role`, the keys they hold there.
    private var commands: [(key: Key, token: Token)] = []
    private var isDecided = false
    private var role: Set<Key> = []
    // The style Command went down under; a change applies at its next press.
    private var commandStyle: ShortcutProfile?
    // ⌘V, ⌃⌘P or ⌃⌘A went to the menus, or a host's menus took a key, so Command's release taps nothing.
    private var commandWentToMenus = false
    // A lone Control in Mac Style, which the next event decides: a left press makes it the secondary click, `isUsed`,
    // and anything else sends it first.
    private var waitingControl: (key: Key, token: Token?, isUsed: Bool)?
    private var personModifiers: Set<Key> = []
    private var guestKeys: Set<Key> = []
    // Keys the guest got while Command was down: AppKit may not deliver their release.
    private var pressedWithCommand: Set<Key> = []
    // Keys whose release goes nowhere: ⌘V's went to the menus, a chord's Space or Q was sent whole.
    private var dropsRelease: Set<Key> = []
    private var buttons: Set<MouseButton> = []
    private var chord = Chord()
    // Windows shows its menus' key tips when Alt goes up before Control, so a whole chord's Option goes up after it.
    private var heldOption: (key: Key, token: Token)?

    public init(
        style: ShortcutProfile?, system: GuestOperatingSystem?, pasteIsTheMacs: Bool = false,
        watchesReleaseChord: Bool = true
    ) {
        self.style = style
        self.system = system
        self.pasteIsTheMacs = pasteIsTheMacs
        self.watchesReleaseChord = watchesReleaseChord
    }

    // What the guest holds of the person's.
    public var held: HeldInput {
        HeldInput(
            keys: guestKeys.sorted(by: Self.order) + guestModifiers.sorted(by: Self.order),
            buttons: buttons.sorted { $0.rawValue < $1.rawValue })
    }

    // Whether a modifier of the person's is down here or in the guest, which a release elsewhere can leave behind.
    public var holdsModifiers: Bool {
        !commands.isEmpty || !guestModifiers.isEmpty || waitingControl != nil
    }

    // A left press is the right button's: Control waits, or the press carries Control alone while the router has no
    // Control, as the click that captures the keyboard does; and no other modifier is down or waits.
    public func isSecondaryClick(eventModifiers: Set<Key>) -> Bool {
        controlWaits && commands.isEmpty && guestModifiers.isEmpty && !eventModifiers.isEmpty
            && eventModifiers.allSatisfy { $0.modifier == .control }
    }

    // Windows and Linux in Mac Style, while the pointer is not held; a macOS guest has no style.
    private var controlWaits: Bool {
        style == .mac && !pointerIsHeld
    }

    // `macModifiers`, the modifier keys the Mac had down at the event, lets go of those whose release went to another
    // event loop, such as the Dock's app switcher, a menu or a window drag; nil when the event does not tell.
    public mutating func route(_ event: Event, _ token: Token, macModifiers: Set<Key>? = nil) -> Outcome {
        var steps = macModifiers.map { sync(to: $0, except: event) } ?? []
        // The held pointer's motion keeps Option for Control's release, so Alt still goes up after Ctrl.
        if let option = heldOption, !isControlRelease(event), event != .motion {
            heldOption = nil
            steps += release(option.key, option.token)
        }
        let outcome = routed(event, token)
        steps += outcome.steps
        let isTouch = Self.touches(event, steps)
        guard isWatching else {
            return Outcome(steps, releasesKeyboard: outcome.releasesKeyboard, isTouch: isTouch)
        }
        return Outcome(steps.filter(Self.isForTheMenus), releasesKeyboard: outcome.releasesKeyboard, isTouch: isTouch)
    }

    // The keys the Mac no longer has down go up in the guest; a Command that has not reached it goes nowhere.
    public mutating func sync(to macModifiers: Set<Key>) -> [Step] {
        let steps = sync(to: macModifiers, except: nil)
        return isWatching ? [] : steps
    }

    // An agent drives the machine: what the guest holds of the person's goes up there, and from here on the router
    // keeps only its own account of the person's keys, so that a key held across this never takes the machine.
    public mutating func watch() -> HeldInput {
        let lifted = captureEnded()
        isWatching = true
        return lifted
    }

    // The person took the machine. The modifiers the Mac still has down go down in the guest, which the window sends,
    // so that their next key has them and their release passes; the keys they pressed meanwhile go nowhere, their
    // releases included, and Command, where it is the router's to decide, starts afresh.
    // In Mac Style a lone Control still down waits, so that the click that took the machine leaves the next secondary.
    public mutating func takeOver(stillDown macModifiers: Set<Key>) -> [Key] {
        var held = macModifiers.filter { key in
            guard let modifier = key.modifier else { return false }
            return modifier != .command || style == nil
        }.sorted(by: Self.order)
        let pressed = guestKeys
        _ = captureEnded()
        isWatching = false
        dropsRelease = pressed
        // State without sides names both Controls.
        if controlWaits, let control = held.first, held.allSatisfy({ $0.modifier == .control }) {
            waitingControl = (control, nil, false)
            held = []
        }
        personModifiers = Set(held)
        return held
    }

    // The modifiers `sync` would let go of.
    public func modifiersGone(from macModifiers: Set<Key>) -> Set<Key> {
        Set(commands.map(\.key)).union(personModifiers).union(waitingControl.map { [$0.key] } ?? [])
            .subtracting(macModifiers)
    }

    // A button's release, which AppKit dispatches to the view as it is.
    public mutating func buttonUp(_ button: MouseButton) {
        buttons.remove(button)
    }

    // A menu being tracked or a window drag takes the releases of the keys and buttons the guest holds, so they go up
    // there now and their later releases go nowhere. The Mac's modifier state tells of the modifiers.
    public mutating func trackingBegan() -> HeldInput {
        let lifted = HeldInput(
            keys: guestKeys.sorted(by: Self.order), buttons: buttons.sorted { $0.rawValue < $1.rawValue })
        guestKeys = []
        pressedWithCommand = []
        buttons = []
        return isWatching ? HeldInput() : lifted
    }

    // What the guest has down goes up there; a Command that never reached it goes nowhere. While watching the guest
    // has nothing of the person's.
    public mutating func captureEnded() -> HeldInput {
        let lifted = isWatching ? HeldInput() : held
        commands = []
        isDecided = false
        role = []
        commandStyle = nil
        commandWentToMenus = false
        waitingControl = nil
        personModifiers = []
        guestKeys = []
        pressedWithCommand = []
        dropsRelease = []
        buttons = []
        chord = Chord()
        heldOption = nil
        return lifted
    }

    private var guestModifiers: Set<Key> {
        personModifiers.union(role).union(heldOption.map { [$0.key] } ?? [])
    }

    private func isDownInGuest(_ key: Key) -> Bool {
        guestModifiers.contains(key)
    }

    private func isAnyDownInGuest(_ modifier: KeyModifier) -> Bool {
        guestModifiers.contains { $0.modifier == modifier }
    }

    // A key down that went to the guest, or the release of a Command whose tap did.
    private static func touches(_ event: Event, _ steps: [Step]) -> Bool {
        switch event {
        case .keyDown(_, isRepeat: false, _):
            steps.contains { step in
                switch step {
                case .key(let transition, _): transition.isDown
                case .pass: true
                case .menus, .pointer: false
                }
            }
        case .modifier(let key, isDown: false) where key.modifier == .command:
            steps.contains { step in
                if case .key(let transition, _) = step { transition.isDown } else { false }
            }
        default:
            false
        }
    }

    private static func isForTheMenus(_ step: Step) -> Bool {
        if case .menus = step { true } else { false }
    }

    private func isControlRelease(_ event: Event) -> Bool {
        guard case .modifier(let key, false) = event else { return false }
        return key.modifier == .control
    }

    private mutating func routed(_ event: Event, _ token: Token) -> Outcome {
        switch event {
        case .keyDown(let key, let isRepeat, let characters):
            return Outcome(keyDown(key, isRepeat: isRepeat, characters: characters, token))
        case .keyUp(let key):
            return Outcome(keyUp(key, token))
        case .modifier(.capsLock, _):
            chord.interrupt()
            // Each change of the Caps Lock flag is a press of the key.
            return Outcome(sendWaitingControl() + [.key(.down(.capsLock), token), .key(.up(.capsLock), nil)])
        case .modifier(let key, let isDown) where key.modifier == .command && style != nil:
            return Outcome(isDown ? commandDown(key, token) : commandUp(key, token))
        case .modifier(let key, let isDown):
            return isDown ? Outcome(modifierDown(key, token)) : modifierUp(key, token)
        case .unnamed:
            chord.interrupt()
            return Outcome([.pass(token)])
        case .pointer(let button):
            chord.interrupt()
            let steps = sendWaitingControl() + decide(byKey: nil, characters: nil).steps
            if let button {
                buttons.insert(button)
            }
            return Outcome(steps + [.pointer])
        case .secondaryClick:
            chord.interrupt()
            waitingControl?.isUsed = true
            buttons.insert(.right)
            return Outcome([.pointer])
        case .motion:
            if pointerIsHeld {
                chord.interrupt()
            }
            return Outcome()
        case .menusTook:
            chord.interrupt()
            commandWentToMenus = true
            waitingControl?.isUsed = true
            return Outcome()
        }
    }

    // MARK: - Keys

    private mutating func keyDown(_ key: Key, isRepeat: Bool, characters: String?, _ token: Token) -> [Step] {
        chord.interrupt()
        let commandWaits = !commands.isEmpty && !isDecided
        let goesToTheMenus =
            if pasteIsTheMacs, Self.types(characters, "v") {
                commandWaits && personModifiers.isEmpty && waitingControl == nil
            } else if capturePointerIsTheMacs, Self.types(characters, "p") {
                commandWaits && isControlAlone
            } else if appsOnlyIsTheMacs, Self.types(characters, "a") {
                commandWaits && isControlAlone
            } else {
                false
            }
        if goesToTheMenus {
            if isRepeat { return [] }
            commandWentToMenus = true
            waitingControl?.isUsed = true
            dropsRelease.insert(key)
            return [.menus(token)]
        }
        // The guest repeats a key it holds itself.
        guard !isRepeat else { return [] }
        // A ⌘V or a chord's key whose release never came: this press and its release are the guest's.
        dropsRelease.remove(key)
        let control = sendWaitingControl()
        let decision = decide(byKey: key, characters: characters)
        guard !decision.tookTheKey else { return control + decision.steps }
        guestKeys.insert(key)
        if isAnyDownInGuest(.command) || !commands.isEmpty {
            pressedWithCommand.insert(key)
        }
        return control + decision.steps + [.key(.down(key), token)]
    }

    // Control and no other modifier of the person's: waiting in Mac Style, in the guest in PC Style.
    private var isControlAlone: Bool {
        if waitingControl != nil {
            return personModifiers.isEmpty
        }
        return !personModifiers.isEmpty && personModifiers.allSatisfy { $0.modifier == .control }
    }

    private mutating func keyUp(_ key: Key, _ token: Token) -> [Step] {
        if dropsRelease.remove(key) != nil { return [] }
        guard guestKeys.remove(key) != nil else { return [] }
        pressedWithCommand.remove(key)
        return [.key(.up(key), token)]
    }

    // MARK: - Command

    private mutating func commandDown(_ key: Key, _ token: Token) -> [Step] {
        chord.interrupt()
        guard !commands.contains(where: { $0.key == key }) else { return [] }
        if commands.isEmpty {
            commandStyle = style
            commandWentToMenus = false
            isDecided = false
        }
        commands.append((key, token))
        // In PC Style a Command pressed once the others decided is its side's Windows key at once.
        guard commandStyle == .pc, isDecided else { return [] }
        return press(key, token, into: \.role)
    }

    private mutating func commandUp(_ key: Key, _ token: Token) -> [Step] {
        guard let index = commands.firstIndex(where: { $0.key == key }) else { return [] }
        var steps: [Step] = []
        // A lone tap, as Windows opens Start and GNOME the overview on. Mac Style sends nothing for it.
        if !isDecided, commandStyle == .pc, !commandWentToMenus {
            steps += decide(byKey: nil, characters: nil).steps
        }
        commands.remove(at: index)
        if commands.isEmpty {
            steps += liftPressedWithCommand()
        }
        if isDecided, commandStyle == .pc {
            steps += release(key, token, from: \.role)
        }
        if commands.isEmpty {
            steps += endCommand()
        }
        return steps
    }

    // AppKit may deliver no release of a key pressed with Command, so those go up with it.
    private mutating func liftPressedWithCommand() -> [Step] {
        defer { pressedWithCommand = [] }
        return pressedWithCommand.sorted(by: Self.order).compactMap { key in
            guestKeys.remove(key).map { .key(.up($0), nil) }
        }
    }

    // Keys pressed with Command go up with it, then what it was in the guest.
    private mutating func endCommand() -> [Step] {
        var steps = liftPressedWithCommand()
        for key in role.sorted(by: Self.order) {
            steps += release(key, nil, from: \.role)
        }
        isDecided = false
        commandStyle = nil
        commandWentToMenus = false
        return steps
    }

    // What an undecided Command becomes, from the key that follows it or a click or scroll (nil); Mac Style sends
    // Space and Q whole, and they take Command back to undecided.
    // A Control that waits beside Command goes first.
    private mutating func decide(byKey key: Key?, characters: String?) -> (
        steps: [Step], tookTheKey: Bool
    ) {
        guard !commands.isEmpty, !isDecided else { return ([], false) }
        let control = sendWaitingControl()
        switch commandStyle {
        case .pc:
            isDecided = true
            return (control + commands.flatMap { press($0.key, $0.token, into: \.role) }, false)
        case .mac:
            let others = personModifiers
            switch key {
            case .tab where others.isSubset(of: [.shift, .rightShift]):
                isDecided = true
                return (control + press(.option, nil, into: \.role), false)
            case .space where others.isEmpty:
                dropsRelease.insert(.space)
                return ([.key(.down(.command), nil), .key(.up(.command), nil)], true)
            case let key? where Self.types(characters, "q") && others.isEmpty && system == .windows:
                dropsRelease.insert(key)
                return (
                    [.key(.down(.option), nil), .key(.down(.f4), nil), .key(.up(.f4), nil), .key(.up(.option), nil)],
                    true
                )
            default:
                isDecided = true
                return (control + press(.control, nil, into: \.role), false)
            }
        case nil:
            return (control, false)
        }
    }

    // The waiting Control goes to the guest before the event that decides it.
    private mutating func sendWaitingControl() -> [Step] {
        guard let waiting = waitingControl else { return [] }
        waitingControl = nil
        return press(waiting.key, waiting.token, into: \.personModifiers)
    }

    // MARK: - Shift, Control and Option

    // A lone Control in Mac Style waits, a waiting Command apart; Shift, Option or another Control send it first. The
    // chord sees the press when it happens.
    private mutating func modifierDown(_ key: Key, _ token: Token) -> [Step] {
        guard let modifier = key.modifier, waitingControl?.key != key else { return [] }
        let othersDown = !commands.isEmpty || personModifiers.contains { !Chord.isChordKey($0) }
        chord.down(key, modifier, othersDown: othersDown)
        if modifier == .control, controlWaits, waitingControl == nil, guestModifiers.isEmpty {
            waitingControl = (key, token, false)
            return []
        }
        return sendWaitingControl() + press(key, token, into: \.personModifiers)
    }

    // A waiting Control let go unused is a tap; used by a secondary click or ⌃⌘P, nothing.
    private mutating func modifierUp(_ key: Key, _ token: Token) -> Outcome {
        if let waiting = waitingControl, waiting.key == key {
            waitingControl = nil
            let releases = chord.up(key) && watchesReleaseChord
            let steps: [Step] = waiting.isUsed ? [] : [.key(.down(key), waiting.token), .key(.up(key), token)]
            return Outcome(steps, releasesKeyboard: releases)
        }
        guard let modifier = key.modifier, personModifiers.contains(key) else { return Outcome() }
        if modifier == .option, chord.isWhole, isAnyDownInGuest(.control) {
            _ = chord.up(key)
            personModifiers.remove(key)
            heldOption = (key, token)
            return Outcome()
        }
        var steps: [Step] = []
        if modifier == .command, commands.isEmpty,
            !guestModifiers.contains(where: { $0 != key && $0.modifier == .command })
        {
            steps += liftPressedWithCommand()
        }
        steps += release(key, token, from: \.personModifiers)
        if modifier == .control, !isAnyDownInGuest(.control), let option = heldOption {
            heldOption = nil
            steps += release(option.key, nil)
        }
        let releases = chord.up(key) && watchesReleaseChord
        return Outcome(steps, releasesKeyboard: releases)
    }

    // MARK: - The Mac's modifier state

    private mutating func sync(to macModifiers: Set<Key>, except event: Event?) -> [Step] {
        var own: Key?
        if case .modifier(let key, _) = event {
            own = key
        }
        var steps: [Step] = []
        for command in commands.map(\.key) where !macModifiers.contains(command) && command != own {
            commands.removeAll { $0.key == command }
            if commands.isEmpty {
                steps += liftPressedWithCommand()
            }
            if isDecided, commandStyle == .pc {
                steps += release(command, nil, from: \.role)
            }
            if commands.isEmpty {
                steps += endCommand()
            }
        }
        for key in personModifiers.sorted(by: Self.order) where !macModifiers.contains(key) && key != own {
            steps += release(key, nil, from: \.personModifiers)
            chord = Chord()
        }
        // A waiting Control gone from the Mac never reached the guest.
        if let waiting = waitingControl, !macModifiers.contains(waiting.key), waiting.key != own {
            waitingControl = nil
            chord = Chord()
        }
        if let option = heldOption, !macModifiers.contains(option.key), !isAnyDownInGuest(.control) {
            heldOption = nil
            steps += release(option.key, nil)
        }
        return steps
    }

    // MARK: - The guest's modifiers

    // A key the guest has down already, as the person's or as Command's role, gets no second press.
    private mutating func press(_ key: Key, _ token: Token?, into set: WritableKeyPath<Self, Set<Key>>) -> [Step] {
        let wasDown = isDownInGuest(key)
        self[keyPath: set].insert(key)
        return wasDown ? [] : [.key(.down(key), token)]
    }

    private mutating func release(_ key: Key, _ token: Token?, from set: WritableKeyPath<Self, Set<Key>>) -> [Step] {
        guard self[keyPath: set].remove(key) != nil else { return [] }
        return release(key, token)
    }

    private func release(_ key: Key, _ token: Token?) -> [Step] {
        isDownInGuest(key) ? [] : [.key(.up(key), token)]
    }

    private static func types(_ characters: String?, _ letter: String) -> Bool {
        characters?.lowercased() == letter
    }

    private static func order(_ first: Key, _ second: Key) -> Bool {
        first.rawValue < second.rawValue
    }
}

// Control and Option, either side, pressed and let go with nothing between.
private struct Chord {
    private var down: Set<Key> = []
    private var hasControl = false
    private var hasOption = false
    private var isSpoiled = false

    static func isChordKey(_ key: Key) -> Bool {
        key.modifier == .control || key.modifier == .option
    }

    mutating func down(_ key: Key, _ modifier: KeyModifier, othersDown: Bool) {
        guard modifier == .control || modifier == .option else {
            isSpoiled = true
            return
        }
        if down.isEmpty {
            hasControl = false
            hasOption = false
            isSpoiled = othersDown
        }
        down.insert(key)
        if modifier == .control { hasControl = true } else { hasOption = true }
    }

    // Control and Option went down with nothing between, so far.
    var isWhole: Bool {
        hasControl && hasOption && !isSpoiled
    }

    // True when the last of the chord's keys went up and the chord was whole.
    mutating func up(_ key: Key) -> Bool {
        guard down.remove(key) != nil, down.isEmpty else { return false }
        defer { self = Chord() }
        return hasControl && hasOption && !isSpoiled
    }

    mutating func interrupt() {
        isSpoiled = true
    }
}
