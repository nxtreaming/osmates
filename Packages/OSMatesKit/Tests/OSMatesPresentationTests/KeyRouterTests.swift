import OSMatesDomain
import OSMatesPresentation
import Testing

// Where the person's keys go while a machine's window holds the keyboard (ADR-0048, ADR-0054).
@Suite struct KeyRouterTests {
    // Each event's token names it, as "q↓" or "command↑". A step with the person's own event reads as its token, and
    // one the router made reads in parentheses, as "(control↓)".
    final class Router {
        var router: KeyRouter<String>

        init(
            style: ShortcutProfile? = .pc, system: GuestOperatingSystem? = .windows, pasteIsTheMacs: Bool = false,
            watchesReleaseChord: Bool = true
        ) {
            router = KeyRouter(
                style: style, system: system, pasteIsTheMacs: pasteIsTheMacs, watchesReleaseChord: watchesReleaseChord)
        }

        // `characters` are what the Mac's layout types for the key, a US layout's letter unless given.
        func down(_ key: Key, mac: Set<Key>? = nil, characters: String? = nil) -> [String] {
            route(key, isDown: true, mac: mac, characters: characters).steps
        }
        func up(_ key: Key, mac: Set<Key>? = nil) -> [String] { route(key, isDown: false, mac: mac).steps }
        func releases(_ key: Key) -> Bool { route(key, isDown: false, mac: nil).releases }
        func touches(_ key: Key) -> Bool {
            router.route(
                .keyDown(key, isRepeat: false, characters: Self.us(key)), "\(key.rawValue)↓", macModifiers: nil
            )
            .isTouch
        }
        // The whole outcome of a key's press or release, and its steps as `down` and `up` give them.
        func outcome(_ key: Key, isDown: Bool, isRepeat: Bool = false) -> (steps: [String], isTouch: Bool) {
            let token = "\(key.rawValue)\(isDown ? "↓" : "↑")"
            let event: KeyRouter<String>.Event =
                key.modifier != nil || key == .capsLock
                ? .modifier(key, isDown: isDown)
                : isDown ? .keyDown(key, isRepeat: isRepeat, characters: Self.us(key)) : .keyUp(key)
            let outcome = router.route(event, token, macModifiers: nil)
            return (describe(outcome.steps), outcome.isTouch)
        }
        func repeated(_ key: Key) -> [String] {
            describe(router.route(.keyDown(key, isRepeat: true, characters: Self.us(key)), "\(key.rawValue)↻"))
        }
        func pointer(_ button: MouseButton? = .left, mac: Set<Key>? = nil) -> [String] {
            describe(router.route(.pointer(button), button == nil ? "scroll" : "click", macModifiers: mac))
        }
        func sync(_ mac: Set<Key>) -> [String] { describe(router.sync(to: mac)) }
        var heldKeys: [Key] { router.held.keys }

        private func route(_ key: Key, isDown: Bool, mac: Set<Key>?, characters: String? = nil) -> (
            steps: [String], releases: Bool
        ) {
            let token = "\(key.rawValue)\(isDown ? "↓" : "↑")"
            let event: KeyRouter<String>.Event =
                key.modifier != nil || key == .capsLock
                ? .modifier(key, isDown: isDown)
                : isDown ? .keyDown(key, isRepeat: false, characters: characters ?? Self.us(key)) : .keyUp(key)
            let outcome = router.route(event, token, macModifiers: mac)
            return (describe(outcome.steps), outcome.releasesKeyboard)
        }

        private static func us(_ key: Key) -> String? {
            key.rawValue.count == 1 ? key.rawValue : nil
        }

        private func describe(_ outcome: KeyRouter<String>.Outcome) -> [String] {
            describe(outcome.steps)
        }

        func describe(_ steps: [KeyRouter<String>.Step]) -> [String] {
            steps.map { step in
                switch step {
                case .key(let transition, let token?):
                    token == transition.description ? token : "\(transition) for \(token)"
                case .key(let transition, nil): "(\(transition))"
                case .pass(let token): "pass \(token)"
                case .menus(let token): "menus \(token)"
                case .pointer: "pointer"
                }
            }
        }
    }

    // MARK: - Capture (ADR-0048)

    @Test func routesEveryKeyToTheGuestWhileCaptured() {
        let keys = Router()
        #expect(keys.down(.a) == ["a↓"])
        #expect(keys.up(.a) == ["a↑"])
        #expect(keys.down(.shift) == ["shift↓"])
        #expect(keys.down(.f13) == ["f13↓"])
        #expect(keys.down(.intlYen) == ["intl-yen↓"])
        #expect(keys.up(.shift) == ["shift↑"])
    }

    @Test(arguments: [ShortcutProfile.mac, .pc])
    func holdsCommandUntilTheNextEvent(style: ShortcutProfile) {
        let keys = Router(style: style)
        #expect(keys.down(.command) == [])
        #expect(keys.down(.rightCommand) == [], "held with the first")
    }

    @Test(arguments: [ShortcutProfile.mac, .pc])
    func commandVStaysReservedInBothStyles(style: ShortcutProfile) {
        let keys = Router(style: style, pasteIsTheMacs: true)
        _ = keys.down(.command)
        #expect(keys.down(.v) == ["menus v↓"])
        #expect(keys.repeated(.v) == [], "one paste")
        #expect(keys.up(.v) == [])
        #expect(keys.up(.command) == [], "no Windows key tap")
        #expect(keys.router.held.isEmpty)
    }

    // The person's key pauses an agent once it reaches the guest; ⌘V for the Mac's paste and a lone Command do not
    // (ADR-0077 point 9).
    @Test(arguments: [ShortcutProfile.mac, .pc])
    func aKeyForTheGuestIsThePersonsInput(style: ShortcutProfile) {
        let keys = Router(style: style, pasteIsTheMacs: true)
        #expect(keys.touches(.a))
        _ = keys.up(.a)
        let command = keys.router.route(.modifier(.command, isDown: true), "command↓", macModifiers: nil)
        #expect(!command.isTouch, "Command waits for the next event")
        #expect(!keys.touches(.v), "Edit > Paste takes it")
        _ = keys.up(.v)
        _ = keys.up(.command)
        _ = keys.down(.command)
        #expect(keys.touches(.w), "⌘W goes to the guest while it holds the keyboard")
    }

    // AppKit may deliver no release of a key pressed with Command, ⌘V's too.
    @Test func aPasteWithoutItsReleaseLeavesTheNextVToTheGuest() {
        let keys = Router(pasteIsTheMacs: true)
        _ = keys.down(.command)
        #expect(keys.down(.v) == ["menus v↓"])
        #expect(keys.up(.command) == [])
        #expect(keys.down(.v) == ["v↓"])
        #expect(keys.up(.v) == ["v↑"])
        #expect(keys.router.held.isEmpty)
    }

    @Test func commandVGoesToTheGuestOtherwise() {
        let keys = Router(pasteIsTheMacs: false)
        _ = keys.down(.command)
        #expect(keys.down(.v) == ["command↓", "v↓"])
        let shifted = Router(pasteIsTheMacs: true)
        _ = shifted.down(.command)
        #expect(shifted.down(.shift) == ["shift↓"], "Shift does not decide Command")
        #expect(shifted.down(.v) == ["command↓", "v↓"], "⌘⇧V is the guest's")
    }

    // macOS takes ⌘Tab, and the window loses the keyboard before anything else comes.
    @Test(arguments: [ShortcutProfile.mac, .pc])
    func commandTabLeavesNoLoneCommandTap(style: ShortcutProfile) {
        let keys = Router(style: style)
        _ = keys.down(.command)
        #expect(keys.router.captureEnded().isEmpty)
        #expect(keys.up(.command) == [], "its press never reached the guest")
    }

    // A macOS guest does nothing on Command alone, so Command goes at once there, as it is.
    @Test func sendsCommandAtOnceToAMac() {
        let keys = Router(style: nil, system: .macOS)
        #expect(keys.down(.command) == ["command↓"])
        #expect(keys.down(.q) == ["q↓"])
        #expect(keys.up(.command) == ["(q↑)", "command↑"], "AppKit may not deliver Q's release")
    }

    @Test func sendsAReleaseWhereItsPressWent() {
        let keys = Router(pasteIsTheMacs: true)
        _ = keys.down(.a)
        _ = keys.down(.command)
        #expect(keys.up(.a) == ["a↑"], "pressed before Command, released while it waits")
        #expect(keys.down(.v) == ["menus v↓"])
        #expect(keys.up(.v) == [])
    }

    @Test func dropsAReleaseWithoutItsPress() {
        let keys = Router()
        #expect(keys.up(.a) == [])
        #expect(keys.up(.shift) == [])
        #expect(keys.up(.command) == [])
    }

    @Test(arguments: [
        [Key.control, .option, .control, .option], [.option, .control, .control, .option],
        [.rightControl, .rightOption, .rightOption, .rightControl], [.control, .rightOption, .control, .rightOption],
    ])
    func releasesOnControlOptionAlone(order: [Key]) {
        let keys = Router()
        #expect(keys.down(order[0]) == ["\(order[0].rawValue)↓"], "the guest sees them")
        _ = keys.down(order[1])
        #expect(!keys.releases(order[2]))
        #expect(keys.releases(order[3]))
    }

    // Windows 11's Notepad showed its key tips for Control, Alt, Alt up, Control up, and nothing with Control up first.
    @Test(arguments: [Key.option, .rightOption])
    func theGuestGetsTheChordsOptionReleaseAfterControls(option: Key) {
        let keys = Router()
        _ = keys.down(.control)
        _ = keys.down(option)
        #expect(keys.up(option) == [], "Option waits for Control")
        #expect(keys.heldKeys.contains(option))
        #expect(keys.up(.control) == ["control↑", "(\(option.rawValue)↑)"], "with no Control in its flags")
        #expect(keys.router.held.isEmpty)
    }

    @Test func aWaitingOptionReleaseGoesBeforeTheNextEvent() {
        let typed = Router()
        _ = typed.down(.control)
        _ = typed.down(.option)
        _ = typed.up(.option)
        #expect(typed.down(.a) == ["option↑", "a↓"])
        let clicked = Router()
        _ = clicked.down(.control)
        _ = clicked.down(.option)
        _ = clicked.up(.option)
        #expect(clicked.pointer() == ["option↑", "pointer"])
        let ended = Router()
        _ = ended.down(.control)
        _ = ended.down(.option)
        _ = ended.up(.option)
        #expect(Set(ended.router.captureEnded().keys) == [.control, .option])
    }

    @Test func anOptionReleaseAfterAKeyGoesAtOnce() {
        let keys = Router()
        _ = keys.down(.control)
        _ = keys.down(.option)
        _ = keys.down(.t)
        _ = keys.up(.t)
        #expect(keys.up(.option) == ["option↑"], "Windows shows no key tips after another key")
    }

    @Test func keepsCaptureWhenAKeyButtonOrScrollCameBetween() {
        let typed = Router()
        _ = typed.down(.control)
        _ = typed.down(.option)
        _ = typed.down(.a)
        _ = typed.up(.a)
        _ = typed.up(.control)
        #expect(!typed.releases(.option))
        let clicked = Router()
        _ = clicked.down(.control)
        _ = clicked.down(.option)
        _ = clicked.pointer(nil)
        _ = clicked.up(.option)
        #expect(!clicked.releases(.control))
        let shifted = Router()
        _ = shifted.down(.shift)
        _ = shifted.down(.control)
        _ = shifted.down(.option)
        _ = shifted.up(.control)
        #expect(!shifted.releases(.option), "Shift was down")
        #expect(shifted.down(.control) == ["control↓"])
        let commanded = Router(style: .mac)
        _ = commanded.down(.command)
        _ = commanded.down(.control)
        _ = commanded.down(.option)
        _ = commanded.up(.control)
        #expect(!commanded.releases(.option), "Command was down")
    }

    @Test func ignoresTheChordWhileVoiceOverRuns() {
        let keys = Router(watchesReleaseChord: false)
        _ = keys.down(.control)
        _ = keys.down(.option)
        _ = keys.up(.control)
        #expect(!keys.releases(.option))
    }

    @Test func dropsRepeatsTheGuestMakesItself() {
        let keys = Router()
        _ = keys.down(.a)
        #expect(keys.repeated(.a) == [])
        #expect(keys.up(.a) == ["a↑"])
    }

    // Each change of the Caps Lock flag is a press of the key.
    @Test func capsLockIsAPress() {
        let keys = Router()
        #expect(keys.down(.capsLock) == ["caps-lock↓", "(caps-lock↑)"])
        #expect(keys.router.held.isEmpty)
    }

    @Test func passesAKeyNoKeyNamesAsItIs() {
        var router = KeyRouter<String>(style: nil, system: .macOS)
        guard case .pass("fn")? = router.route(.unnamed, "fn").steps.first else {
            Issue.record("fn was not passed")
            return
        }
    }

    @Test func listsThePersonsHeldKeysToLift() {
        let keys = Router()
        _ = keys.down(.shift)
        _ = keys.down(.a)
        _ = keys.down(.command)
        _ = keys.pointer(.left)
        #expect(
            keys.router.captureEnded() == HeldInput(keys: [.a, .command, .shift], buttons: [.left]),
            "keys, then modifiers, then buttons")
        #expect(keys.router.held.isEmpty)
    }

    @Test func aButtonsReleaseLeavesNothingToLift() {
        let keys = Router()
        _ = keys.pointer(.right)
        keys.router.buttonUp(.right)
        #expect(keys.router.captureEnded().isEmpty)
    }

    // MARK: - Mac Style (ADR-0054)

    @Test func commandCIsControlCOnWindows() {
        let keys = Router(style: .mac)
        #expect(keys.down(.command) == [])
        #expect(keys.down(.c) == ["(control↓)", "c↓"])
        #expect(keys.up(.c) == ["c↑"])
        #expect(keys.up(.command) == ["(control↑)"])
        #expect(keys.router.held.isEmpty)
    }

    @Test func macStyleSendsControlForCommandShortcuts() {
        let keys = Router(style: .mac)
        for key in [Key.a, .z, .s, .w, .left] {
            _ = keys.down(.command)
            #expect(keys.down(key) == ["(control↓)", "\(key.rawValue)↓"], "\(key)")
            _ = keys.up(key)
            _ = keys.up(.command)
        }
    }

    @Test func commandTabHoldsAltAcrossTabs() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        #expect(keys.down(.tab) == ["(option↓)", "tab↓"])
        #expect(keys.up(.tab) == ["tab↑"])
        #expect(keys.down(.tab) == ["tab↓"])
        #expect(keys.up(.tab) == ["tab↑"])
        #expect(keys.up(.command) == ["(option↑)"], "letting Command go picks")
    }

    @Test func commandShiftTabHoldsAltWithShift() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        #expect(keys.down(.shift) == ["shift↓"])
        #expect(keys.down(.tab) == ["(option↓)", "tab↓"])
    }

    @Test func commandSpaceTapsTheWindowsKeyOnce() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        #expect(keys.down(.space) == ["(command↓)", "(command↑)"])
        #expect(keys.repeated(.space) == [])
        #expect(keys.up(.space) == [], "Space's release is dropped")
        #expect(keys.up(.command) == [])
    }

    @Test func commandSpaceTwiceTapsTwice() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        #expect(keys.down(.space) == ["(command↓)", "(command↑)"])
        _ = keys.up(.space)
        #expect(keys.down(.space) == ["(command↓)", "(command↑)"])
    }

    @Test func commandQThenWIsAltF4ThenControlW() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        #expect(keys.down(.q) == ["(option↓)", "(f4↓)", "(f4↑)", "(option↑)"])
        #expect(keys.up(.q) == [])
        #expect(keys.down(.w) == ["(control↓)", "w↓"])
    }

    // ⌘Q quits and ⌘V pastes on the Mac by what the layout types, not by the key's place.
    @Test func commandQIsAltF4ByTheCharacterOnAZERTY() {
        let selectAll = Router(style: .mac)
        _ = selectAll.down(.command)
        #expect(selectAll.down(.q, characters: "a") == ["(control↓)", "q↓"])
        let quit = Router(style: .mac)
        _ = quit.down(.command)
        #expect(quit.down(.a, characters: "q") == ["(option↓)", "(f4↓)", "(f4↑)", "(option↑)"])
        #expect(quit.up(.a) == [])
    }

    @Test func commandVIsTheMacsPasteByTheCharacterOnDvorak() {
        let keys = Router(style: .mac, pasteIsTheMacs: true)
        _ = keys.down(.command)
        #expect(keys.down(.period, characters: "v") == ["menus .↓"])
        #expect(keys.up(.period) == [])
        #expect(keys.down(.v, characters: "k") == ["(control↓)", "v↓"])
    }

    @Test func commandSpaceThenTabTapsThenHoldsAlt() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        _ = keys.down(.space)
        _ = keys.up(.space)
        #expect(keys.down(.tab) == ["(option↓)", "tab↓"])
    }

    // A lone Control waits for the next event in Mac Style, and goes before it (ADR-0113).
    @Test func commandSpaceWithControlIsControlSpace() {
        let keys = Router(style: .mac)
        #expect(keys.down(.control) == [])
        _ = keys.down(.command)
        #expect(keys.down(.space) == ["control↓", "space↓"], "Control is down")
        #expect(keys.up(.space) == ["space↑"])
        #expect(keys.up(.command) == [], "the person still holds Control")
        #expect(keys.up(.control) == ["control↑"])
    }

    // GNOME's and KDE's apps quit on Ctrl+Q; Super opens GNOME's overview.
    @Test func commandQIsControlQOnLinux() {
        let keys = Router(style: .mac, system: .linux)
        _ = keys.down(.command)
        #expect(keys.down(.q) == ["(control↓)", "q↓"])
    }

    @Test func commandSpaceTapsSuperOnLinux() {
        let keys = Router(style: .mac, system: .linux)
        _ = keys.down(.command)
        #expect(keys.down(.space) == ["(command↓)", "(command↑)"])
    }

    @Test func aLoneCommandSendsNothingInMacStyle() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        #expect(keys.up(.command) == [])
        #expect(keys.router.held.isEmpty)
    }

    // A role never becomes AltGr.
    @Test func rightCommandTakesLeftHandRoles() {
        let keys = Router(style: .mac)
        _ = keys.down(.rightCommand)
        #expect(keys.down(.c) == ["(control↓)", "c↓"])
        _ = keys.up(.c)
        _ = keys.up(.rightCommand)
        _ = keys.down(.rightCommand)
        #expect(keys.down(.tab) == ["(option↓)", "tab↓"])
    }

    @Test func shiftOptionAndControlDoNotDecideCommand() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        #expect(keys.down(.shift) == ["shift↓"])
        #expect(keys.down(.s) == ["(control↓)", "s↓"])
    }

    @Test func theRoleHoldsUntilCommandGoesUp() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        _ = keys.down(.c)
        _ = keys.up(.c)
        #expect(keys.down(.tab) == ["tab↓"], "Ctrl+Tab: Control holds")
    }

    @Test func commandClickAndScrollUseControl() {
        let clicked = Router(style: .mac)
        _ = clicked.down(.command)
        #expect(clicked.pointer(.left) == ["(control↓)", "pointer"])
        let scrolled = Router(style: .mac)
        _ = scrolled.down(.command)
        #expect(scrolled.pointer(nil) == ["(control↓)", "pointer"])
        #expect(scrolled.up(.command) == ["(control↑)"])
    }

    @Test func oneShotChordsDropTheirKeysRelease() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        _ = keys.down(.q)
        _ = keys.up(.command)
        #expect(keys.up(.q) == [])
        #expect(keys.down(.q) == ["q↓"], "a new press is the guest's")
    }

    @Test func liftsTheRoleKeyWhenCaptureEnds() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        _ = keys.down(.tab)
        #expect(keys.router.captureEnded().keys == [.tab, .option], "Alt held for the switcher goes up")
        #expect(keys.up(.command) == [])
    }

    @Test func styleChangeAppliesAtTheNextCommandPress() {
        let keys = Router(style: .mac)
        _ = keys.down(.command)
        keys.router.style = .pc
        #expect(keys.down(.c) == ["(control↓)", "c↓"], "the press it went down with")
        _ = keys.up(.c)
        _ = keys.up(.command)
        _ = keys.down(.command)
        #expect(keys.down(.c) == ["command↓", "c↓"])
    }

    // MARK: - PC Style

    @Test func pcStyleSendsTheGUIKeyOfItsSide() {
        let keys = Router(style: .pc)
        _ = keys.down(.rightCommand)
        #expect(keys.down(.c) == ["right-command↓", "c↓"])
        #expect(keys.up(.rightCommand) == ["(c↑)", "right-command↑"])
    }

    @Test func aLoneCommandTapsTheWindowsKeyInPCStyle() {
        let keys = Router(style: .pc)
        _ = keys.down(.command)
        #expect(keys.up(.command) == ["command↓", "command↑"])
        #expect(keys.router.held.isEmpty)
    }

    @Test func sendsCommandBeforeAClickOrScroll() {
        let keys = Router(style: .pc)
        _ = keys.down(.command)
        #expect(keys.pointer(.left) == ["command↓", "pointer"])
        #expect(keys.pointer(nil) == ["pointer"])
        #expect(keys.up(.command) == ["command↑"])
    }

    // AppKit may deliver no release of a key pressed with Command.
    @Test func liftsKeysPressedWithCommandWhenCommandGoesUp() {
        let keys = Router(style: .pc)
        _ = keys.down(.command)
        _ = keys.down(.q)
        #expect(keys.up(.command) == ["(q↑)", "command↑"])
        #expect(keys.up(.q) == [], "already up in the guest")
    }

    // MARK: - Releases that went elsewhere (WE-11's held Windows key)

    // The Dock's switcher took Command's release while the window stayed key: the next key is not a shortcut.
    @Test(arguments: [ShortcutProfile.mac, .pc])
    func aCommandWhoseReleaseWentElsewhereNeverReachesTheGuest(style: ShortcutProfile) {
        let keys = Router(style: style)
        _ = keys.down(.command)
        #expect(keys.down(.a, mac: []) == ["a↓"])
        #expect(keys.router.held.keys == [.a])
        let clicked = Router(style: style)
        _ = clicked.down(.command)
        #expect(clicked.pointer(.left, mac: []) == ["pointer"])
    }

    @Test func theGuestLetsGoOfACommandTheMacNoLongerHolds() {
        let keys = Router(style: .pc)
        _ = keys.down(.command)
        _ = keys.down(.c)
        _ = keys.up(.c)
        #expect(keys.pointer(.left, mac: []) == ["(command↑)", "pointer"])
        #expect(keys.router.held.keys.isEmpty)
        #expect(keys.up(.command) == [], "its release went elsewhere")
    }

    @Test func syncLetsGoOfWhatTheMacNoLongerHolds() {
        let keys = Router(style: .mac)
        _ = keys.down(.shift)
        _ = keys.down(.command)
        _ = keys.down(.tab)
        #expect(keys.router.modifiersGone(from: [.shift]) == [.command])
        #expect(keys.sync([.shift]) == ["(tab↑)", "(option↑)"])
        #expect(keys.router.holdsModifiers)
        #expect(keys.sync([]) == ["(shift↑)"])
        #expect(!keys.router.holdsModifiers && keys.router.held.isEmpty)
    }

    // A menu being tracked or a window drag takes the releases of what the guest holds, so it goes up at once; the
    // Mac's state tells of the modifiers.
    @Test func aMenuOrWindowDragLetsGoOfKeysAndButtons() {
        let keys = Router(style: .mac)
        _ = keys.down(.shift)
        _ = keys.down(.command)
        _ = keys.down(.c)
        _ = keys.pointer(.left)
        #expect(keys.router.trackingBegan() == HeldInput(keys: [.c], buttons: [.left]))
        #expect(keys.router.held == HeldInput(keys: [.control, .shift], buttons: []))
        #expect(keys.up(.c) == [], "its release went to the menu")
        #expect(keys.repeated(.c) == [])
        #expect(keys.up(.command) == ["(control↑)"], "nothing pressed with Command goes up twice")
        #expect(keys.down(.a) == ["a↓"], "the next press is the guest's")
    }

    @Test func aModifierWhoseReleaseWentElsewhereGoesUpBeforeTheNextKey() {
        let keys = Router()
        _ = keys.down(.shift)
        #expect(keys.down(.b, mac: [.shift, .rightShift]) == ["b↓"], "a kind without its side keeps what it has")
        #expect(keys.down(.a, mac: []) == ["(shift↑)", "a↓"])
    }

    // The event's own modifier goes through the router as it is, so the release chord still sees it.
    @Test func anEventsOwnModifierIsNotLetGoOfTwice() {
        let keys = Router()
        _ = keys.down(.control, mac: [.control])
        _ = keys.down(.option, mac: [.control, .option])
        #expect(keys.up(.control, mac: [.option]) == ["control↑"])
        #expect(keys.route(upOf: .option, mac: []))
    }
}

extension KeyRouterTests.Router {
    func route(upOf key: Key, mac: Set<Key>) -> Bool {
        router.route(.modifier(key, isDown: false), "\(key.rawValue)↑", macModifiers: mac).releasesKeyboard
    }
}
