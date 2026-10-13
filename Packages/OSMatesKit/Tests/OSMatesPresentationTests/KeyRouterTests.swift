import OSMatesDomain
import OSMatesPresentation
import Testing

// Where the person's keys go while a machine's window holds the keyboard (ADR-0048).
@Suite struct KeyRouterTests {
    static func code(_ key: Key) -> UInt16 {
        MacKeyCodes.code(of: key) ?? 0xFFFF
    }

    // Each event's token names it, as "q↓" or "command↑"; the steps read the same way.
    final class Router {
        var router: KeyRouter<String>

        init(holdsCommand: Bool = true, pasteIsTheMacs: Bool = false, watchesReleaseChord: Bool = true) {
            router = KeyRouter(
                holdsCommand: holdsCommand, pasteIsTheMacs: pasteIsTheMacs, watchesReleaseChord: watchesReleaseChord)
        }

        func down(_ key: Key) -> [String] { route(key, isDown: true).steps }
        func up(_ key: Key) -> [String] { route(key, isDown: false).steps }
        func releases(_ key: Key) -> Bool { route(key, isDown: false).releases }
        func repeated(_ key: Key) -> [String] {
            describe(router.route(.keyDown(code: code(key), isRepeat: true), "\(key.rawValue)↻"))
        }
        func pointer() -> [String] { describe(router.route(.pointer, "click")) }

        private func route(_ key: Key, isDown: Bool) -> (steps: [String], releases: Bool) {
            let token = "\(key.rawValue)\(isDown ? "↓" : "↑")"
            let event: KeyRouter<String>.Event =
                key.modifier != nil || key == .capsLock
                ? .modifier(code: code(key), isDown: isDown)
                : isDown ? .keyDown(code: code(key), isRepeat: false) : .keyUp(code: code(key))
            let outcome = router.route(event, token)
            return (describe(outcome), outcome.releasesKeyboard)
        }

        private func describe(_ outcome: KeyRouter<String>.Outcome) -> [String] {
            outcome.steps.map { step in
                switch step {
                case .guest(let token): token
                case .lift(let code): "lift \(MacKeyCodes.key(for: code)?.rawValue ?? "?")"
                case .menus(let token): "menus \(token)"
                case .pointer: "pointer"
                }
            }
        }

        private func code(_ key: Key) -> UInt16 {
            KeyRouterTests.code(key)
        }
    }

    @Test func routesEveryKeyToTheGuestWhileCaptured() {
        let keys = Router()
        #expect(keys.down(.a) == ["a↓"])
        #expect(keys.up(.a) == ["a↑"])
        #expect(keys.down(.shift) == ["shift↓"])
        #expect(keys.down(.f13) == ["f13↓"])
        #expect(keys.up(.shift) == ["shift↑"])
    }

    @Test func holdsCommandUntilTheNextEvent() {
        let keys = Router()
        #expect(keys.down(.command) == [])
        #expect(keys.down(.rightCommand) == [], "held behind the first")
    }

    @Test func sendsCommandBeforeAShortcutKey() {
        let keys = Router()
        _ = keys.down(.command)
        #expect(keys.down(.q) == ["command↓", "q↓"])
        #expect(keys.up(.q) == ["q↑"])
        #expect(keys.up(.command) == ["command↑"])
    }

    @Test func commandVSendsNoCommandWhileTheClipboardCarriesToTheGuest() {
        let keys = Router(pasteIsTheMacs: true)
        _ = keys.down(.command)
        #expect(keys.down(.v) == ["menus v↓"])
        #expect(keys.repeated(.v) == [], "one paste")
        #expect(keys.up(.v) == [])
        #expect(keys.up(.command) == [], "no Windows key tap")
        #expect(keys.router.heldInGuest.isEmpty)
    }

    // AppKit may deliver no release of a key pressed with Command, ⌘V's too.
    @Test func aPasteWithoutItsReleaseLeavesTheNextVToTheGuest() {
        let keys = Router(pasteIsTheMacs: true)
        _ = keys.down(.command)
        #expect(keys.down(.v) == ["menus v↓"])
        #expect(keys.up(.command) == [])
        #expect(keys.down(.v) == ["v↓"])
        #expect(keys.up(.v) == ["v↑"])
        #expect(keys.router.heldInGuest.isEmpty)
    }

    @Test func commandVGoesToTheGuestOtherwise() {
        let keys = Router(pasteIsTheMacs: false)
        _ = keys.down(.command)
        #expect(keys.down(.v) == ["command↓", "v↓"])
        let shifted = Router(pasteIsTheMacs: true)
        _ = shifted.down(.command)
        _ = shifted.down(.shift)
        #expect(shifted.down(.v) == ["command↓", "shift↓", "v↓"], "⌘⇧V is the guest's")
    }

    @Test func aLoneCommandTapReachesTheGuest() {
        let keys = Router()
        _ = keys.down(.command)
        #expect(keys.up(.command) == ["command↓", "command↑"])
        #expect(keys.router.heldInGuest.isEmpty)
    }

    // macOS takes ⌘Tab, and the window loses the keyboard before anything else comes.
    @Test func commandTabLeavesNoLoneCommandTap() {
        let keys = Router()
        _ = keys.down(.command)
        #expect(keys.router.captureEnded().isEmpty)
        #expect(keys.up(.command) == [], "its press never reached the guest")
    }

    @Test func sendsCommandBeforeAClickOrScroll() {
        let keys = Router()
        _ = keys.down(.command)
        #expect(keys.pointer() == ["command↓", "pointer"])
        #expect(keys.pointer() == ["pointer"])
        #expect(keys.up(.command) == ["command↑"])
    }

    // A macOS guest does nothing on Command alone, so Command goes at once there.
    @Test func sendsCommandAtOnceToAMac() {
        let keys = Router(holdsCommand: false)
        #expect(keys.down(.command) == ["command↓"])
        #expect(keys.down(.q) == ["q↓"])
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
    }

    // AppKit may deliver no release of a key pressed with Command.
    @Test func liftsKeysPressedWithCommandWhenCommandGoesUp() {
        let keys = Router()
        _ = keys.down(.command)
        _ = keys.down(.q)
        #expect(keys.up(.command) == ["lift q", "command↑"])
        #expect(keys.up(.q) == [], "already up in the guest")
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
        #expect(keys.router.heldInGuest.contains(KeyRouterTests.code(option)))
        #expect(keys.up(.control) == ["control↑", "lift \(option.rawValue)"], "with no Control in its flags")
        #expect(keys.router.heldInGuest.isEmpty)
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
        #expect(Set(ended.router.captureEnded()) == [KeyRouterTests.code(.control), KeyRouterTests.code(.option)])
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
        _ = clicked.pointer()
        _ = clicked.up(.option)
        #expect(!clicked.releases(.control))
        let shifted = Router()
        _ = shifted.down(.shift)
        _ = shifted.down(.control)
        _ = shifted.down(.option)
        _ = shifted.up(.control)
        #expect(!shifted.releases(.option), "Shift was down")
        #expect(shifted.down(.control) == ["control↓"])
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

    @Test func capsLockGoesAtOnce() {
        let keys = Router()
        #expect(keys.down(.capsLock) == ["caps-lock↓"])
        #expect(keys.router.heldInGuest.isEmpty)
    }

    @Test func listsThePersonsHeldKeysToLift() {
        let keys = Router()
        _ = keys.down(.shift)
        _ = keys.down(.a)
        _ = keys.down(.command)
        #expect(
            keys.router.captureEnded() == [KeyRouterTests.code(.a), KeyRouterTests.code(.shift)],
            "keys, then modifiers; Command never reached the guest")
        #expect(keys.router.heldInGuest.isEmpty)
    }
}
