import OSMatesDomain
import OSMatesPresentation
import Testing

// In Mac Style a lone Control waits for the next event: a left press makes it the Mac's secondary click, anything
// else sends it first; ⌃⌘P is Machine > Capture Pointer; while the pointer is held Control goes at once and motion
// spoils the chord (ADR-0113).
extension KeyRouterTests {
    static func mac(capturePointer: Bool = false, system: GuestOperatingSystem = .windows) -> Router {
        let keys = Router(style: .mac, system: system)
        keys.router.capturePointerIsTheMacs = capturePointer
        return keys
    }

    // As the window's capture routes a left press: the right button's with the press's own modifiers, when secondary.
    static func click(_ keys: Router, mac: Set<Key>) -> (isSecondary: Bool, steps: [String]) {
        let isSecondary = keys.router.isSecondaryClick(eventModifiers: mac)
        let outcome = keys.router.route(isSecondary ? .secondaryClick : .pointer(.left), "click", macModifiers: mac)
        return (isSecondary, keys.describe(outcome.steps))
    }

    @Test(arguments: [GuestOperatingSystem.windows, .linux])
    func macStyleControlClickIsTheSecondaryClick(system: GuestOperatingSystem) {
        let keys = Self.mac(system: system)

        #expect(keys.down(.control) == [], "Control waits")
        let click = Self.click(keys, mac: [.control])
        #expect(click.isSecondary && click.steps == ["pointer"])
        #expect(keys.up(.control) == [], "the click used it")
        #expect(keys.router.held == HeldInput(keys: [], buttons: [.right]))
    }

    @Test func theSecondaryClicksDragAndReleaseFollowTheRightButton() {
        let keys = Self.mac()
        _ = keys.down(.control)
        _ = Self.click(keys, mac: [.control])

        keys.router.buttonUp(.right)

        #expect(keys.router.held.isEmpty)
        #expect(keys.up(.control) == [])
    }

    @Test func controlHeldClicksSecondaryAgainThroughTheWaitingControl() {
        let keys = Self.mac()
        _ = keys.down(.control)

        for _ in 0..<2 {
            let click = Self.click(keys, mac: [.control])
            #expect(click.isSecondary && click.steps == ["pointer"])
            keys.router.buttonUp(.right)
        }
        #expect(keys.router.holdsModifiers, "Control still waits")
        #expect(keys.up(.control) == [] && !keys.router.holdsModifiers)
    }

    @Test func controlTappedAloneReachesTheGuestOnRelease() {
        let keys = Self.mac()
        #expect(keys.down(.control) == [])
        #expect(keys.up(.control) == ["control↓", "control↑"])
        #expect(keys.router.held.isEmpty)
    }

    @Test func controlThenAKeyIsControl() {
        let keys = Self.mac()
        _ = keys.down(.control)
        #expect(keys.down(.c) == ["control↓", "c↓"])
        #expect(keys.up(.c) == ["c↑"])
        #expect(keys.up(.control) == ["control↑"])
    }

    @Test func controlThenAScrollIsControlScroll() {
        let keys = Self.mac()
        _ = keys.down(.rightControl)
        #expect(keys.pointer(nil) == ["right-control↓", "pointer"])
        #expect(keys.up(.rightControl) == ["right-control↑"])
    }

    @Test func controlThenAnotherButtonIsControl() {
        let keys = Self.mac()
        _ = keys.down(.control)
        #expect(keys.pointer(.middle) == ["control↓", "pointer"])
    }

    @Test func controlThenShiftClickIsCtrlShiftClick() {
        let keys = Self.mac()
        _ = keys.down(.control)
        #expect(keys.down(.shift) == ["control↓", "shift↓"])
        let click = Self.click(keys, mac: [.control, .shift])
        #expect(!click.isSecondary && click.steps == ["pointer"])
    }

    // ADR-0048 point 6: Windows shows no key tips when Alt goes up after Control.
    @Test func controlThenOptionReleasesAndReachesTheGuestAsModifiers() {
        let keys = Self.mac()
        #expect(keys.down(.control) == [])
        #expect(keys.down(.option) == ["control↓", "option↓"])
        #expect(keys.up(.control) == ["control↑"])
        #expect(keys.releases(.option))
        #expect(keys.router.held.isEmpty)
    }

    @Test func optionThenControlReleases() {
        let keys = Self.mac()
        #expect(keys.down(.option) == ["option↓"])
        #expect(keys.down(.control) == ["control↓"], "another modifier is down, so Control goes at once")
        _ = keys.up(.option)
        #expect(keys.releases(.control))
    }

    @Test func commandAndControlWaitTogetherAndAClickIsCtrlClick() {
        let keys = Self.mac()
        #expect(keys.down(.command) == [])
        #expect(keys.down(.control) == [], "waits beside Command")
        let click = Self.click(keys, mac: [.command, .control])
        #expect(!click.isSecondary && click.steps == ["control↓", "pointer"], "Command's role is Control")
        #expect(keys.up(.command) == [])
        #expect(keys.up(.control) == ["control↑"])
    }

    @Test func controlCommandPGoesToTheMenus() {
        let mac = Self.mac(capturePointer: true)
        #expect(mac.down(.control) == [] && mac.down(.command) == [])
        #expect(mac.down(.p) == ["menus p↓"])
        #expect(mac.up(.p) == [] && mac.up(.command) == [] && mac.up(.control) == [], "nothing reaches the guest")

        let pc = Router(style: .pc)
        pc.router.capturePointerIsTheMacs = true
        #expect(pc.down(.control) == ["control↓"] && pc.down(.command) == [])
        #expect(pc.down(.p) == ["menus p↓"])
        #expect(pc.up(.p) == [])
        #expect(pc.up(.command) == [], "no Windows key tap")
        #expect(pc.up(.control) == ["control↑"])
        #expect(pc.router.held.isEmpty)
    }

    // AZERTY has P where US has it; Dvorak types P with the key in R's place.
    @Test func controlCommandPMatchesByTheCommandCharacter() {
        for (key, characters) in [(Key.p, "p"), (.p, "P"), (.r, "p")] {
            let keys = Self.mac(capturePointer: true)
            _ = keys.down(.control)
            _ = keys.down(.command)
            #expect(keys.down(key, characters: characters) == ["menus \(key.rawValue)↓"], "\(key) \(characters)")
        }
        let dvorak = Self.mac(capturePointer: true)
        _ = dvorak.down(.control)
        _ = dvorak.down(.command)
        #expect(dvorak.down(.p, characters: "l") == ["control↓", "p↓"])
    }

    @Test func controlCommandPReachesTheGuestWithoutCapturePointer() {
        let keys = Self.mac(capturePointer: false)
        _ = keys.down(.control)
        _ = keys.down(.command)
        #expect(keys.down(.p) == ["control↓", "p↓"], "Ctrl+P")
    }

    // The click that captures: the router saw no Control, the event says it is down.
    @Test func aControlClickThatCapturesIsSecondary() {
        let keys = Self.mac()
        let click = Self.click(keys, mac: [.control, .rightControl])
        #expect(click.isSecondary && click.steps == ["pointer"])
        #expect(keys.up(.control) == [], "a release whose press never came")
    }

    @Test func aControlShiftClickThatCapturesIsNot() {
        #expect(!Self.mac().router.isSecondaryClick(eventModifiers: [.control, .shift]))
        #expect(!Self.mac().router.isSecondaryClick(eventModifiers: []))
    }

    // After Control-C the guest has Control, so a click is a Ctrl-click.
    @Test func controlMadeByAKeyStaysControlForAClick() {
        let keys = Self.mac()
        _ = keys.down(.control)
        _ = keys.down(.c)
        _ = keys.up(.c)
        let click = Self.click(keys, mac: [.control])
        #expect(!click.isSecondary && click.steps == ["pointer"])
    }

    @Test func pcStyleControlClickStaysCtrlClick() {
        let keys = Router(style: .pc)
        #expect(keys.down(.control) == ["control↓"])
        #expect(!Self.click(keys, mac: [.control]).isSecondary)
    }

    @Test func macOSGuestsGetControlClickAsIs() {
        let keys = Router(style: nil, system: .macOS)
        #expect(keys.down(.control) == ["control↓"])
        #expect(!Self.click(keys, mac: [.control]).isSecondary)
    }

    // Games crouch on Ctrl while they fire.
    @Test func whileThePointerIsHeldControlGoesAtOnceAndClicksStayLeft() {
        let keys = Self.mac()
        keys.router.pointerIsHeld = true
        #expect(keys.down(.control) == ["control↓"])
        let click = Self.click(keys, mac: [.control])
        #expect(!click.isSecondary && click.steps == ["pointer"])
    }

    @Test func motionSpoilsTheChordOnlyWhileThePointerIsHeld() {
        let free = Router()
        _ = free.down(.control)
        _ = free.down(.option)
        _ = free.router.route(.motion, "motion")
        _ = free.up(.control)
        #expect(free.releases(.option), "a move of the free pointer is no event between")

        let held = Router()
        held.router.pointerIsHeld = true
        _ = held.down(.control)
        _ = held.down(.option)
        #expect(held.router.route(.motion, "motion").steps.isEmpty)
        _ = held.up(.control)
        #expect(!held.releases(.option), "a game's look-around with Ctrl and Alt down")
    }

    // Option let go first, then a look-around: Alt still goes up after Ctrl, with Control's release.
    @Test func anOptionLetGoBeforeMotionGoesUpWithControl() {
        for keys in [Router(), Self.mac()] {
            keys.router.pointerIsHeld = true
            #expect(keys.down(.control) == ["control↓"] && keys.down(.option) == ["option↓"])
            #expect(keys.up(.option) == [])

            #expect(keys.router.route(.motion, "motion").steps.isEmpty)

            #expect(keys.up(.control) == ["control↑", "(option↑)"])
            #expect(keys.router.held.isEmpty)
        }
    }

    // How the hold ends from the keyboard: Control is already in the guest.
    @Test func controlCommandPWhileThePointerIsHeldGoesToTheMenus() {
        let keys = Self.mac(capturePointer: true)
        keys.router.pointerIsHeld = true

        #expect(keys.down(.control) == ["control↓"] && keys.down(.command) == [])
        #expect(keys.down(.p) == ["menus p↓"])
        #expect(keys.up(.p) == [] && keys.up(.command) == [])
        #expect(keys.up(.control) == ["control↑"])
        #expect(keys.router.held.isEmpty)
    }

    @Test func captureEndDropsAWaitingControl() {
        let keys = Self.mac()
        _ = keys.down(.control)
        #expect(keys.router.captureEnded().isEmpty, "the guest never had it")
        #expect(keys.up(.control) == [])
    }

    @Test func aWaitingControlGoneFromTheMacGoesNowhere() {
        let keys = Self.mac()
        _ = keys.down(.control)
        #expect(keys.router.modifiersGone(from: []) == [.control])
        #expect(keys.sync([]) == [])
        #expect(!keys.router.holdsModifiers)
        #expect(keys.up(.control) == [])
    }

    // MARK: - Agents (ADR-0085)

    @Test func aWaitingControlWhileWatchingReachesNothing() {
        let keys = Self.mac()
        _ = keys.router.watch()
        #expect(keys.down(.control) == [])
        #expect(keys.up(.control) == [])
        #expect(keys.down(.control) == [] && keys.down(.c) == [])
    }

    @Test func aControlHeldAtTakeOverWaitsInMacStyle() {
        let keys = Self.mac()
        _ = keys.router.watch()

        #expect(keys.router.takeOver(stillDown: [.control, .command]).isEmpty)

        let click = Self.click(keys, mac: [.control])
        #expect(click.isSecondary && click.steps == ["pointer"])
        let typed = Self.mac()
        _ = typed.router.watch()
        _ = typed.router.takeOver(stillDown: [.control])
        #expect(typed.down(.c) == ["(control↓)", "c↓"], "the waiting Control goes before the key")
        let tapped = Self.mac()
        _ = tapped.router.watch()
        _ = tapped.router.takeOver(stillDown: [.control])
        #expect(tapped.up(.control) == ["(control↓)", "control↑"], "an unused Control is a tap")
        let sideless = Self.mac()
        _ = sideless.router.watch()
        #expect(sideless.router.takeOver(stillDown: [.control, .rightControl]).isEmpty, "flags without sides")
        #expect(sideless.router.isSecondaryClick(eventModifiers: [.control, .rightControl]))
    }

    @Test func aControlHeldAtTakeOverGoesDownInPCStyle() {
        let keys = Router(style: .pc)
        _ = keys.router.watch()
        #expect(keys.router.takeOver(stillDown: [.control]) == [.control])
        #expect(!Self.click(keys, mac: [.control]).isSecondary)
    }
}
