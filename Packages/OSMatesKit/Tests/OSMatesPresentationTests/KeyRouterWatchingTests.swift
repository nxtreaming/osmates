import OSMatesDomain
import OSMatesPresentation
import Testing

// While an agent drives, the person's keys reach nothing and the first that would have takes the machine; a key or a
// modifier held across the start of watching never does (ADR-0085, roadmap UI-13).
extension KeyRouterTests {
    @Test func watchingDeliversNothing() {
        let keys = Router()
        _ = keys.router.watch()

        #expect(keys.down(.a) == [])
        #expect(keys.up(.a) == [])
        #expect(keys.down(.shift) == [])
        #expect(keys.up(.shift) == [])
        #expect(keys.sync([]) == [])
    }

    @Test func theFirstKeyForTheGuestTakesControl() {
        let keys = Router()
        _ = keys.router.watch()

        let press = keys.outcome(.b, isDown: true)
        let release = keys.outcome(.b, isDown: false)

        #expect(press.isTouch && press.steps.isEmpty)
        #expect(!release.isTouch && release.steps.isEmpty)
    }

    @Test(arguments: [GuestOperatingSystem.windows, .linux])
    func aCommandTapTakesControlOnWindowsAndLinux(system: GuestOperatingSystem) {
        let keys = Router(style: .pc, system: system)
        _ = keys.router.watch()

        #expect(!keys.outcome(.command, isDown: true).isTouch)
        let tap = keys.outcome(.command, isDown: false)

        #expect(tap.isTouch && tap.steps.isEmpty)
    }

    @Test func modifiersAloneAndTheReleaseChordDoNotTakeControl() {
        let keys = Router()
        _ = keys.router.watch()

        #expect(!keys.outcome(.shift, isDown: true).isTouch)
        #expect(!keys.outcome(.shift, isDown: false).isTouch)
        #expect(!keys.outcome(.capsLock, isDown: true).isTouch)
        #expect(!keys.outcome(.control, isDown: true).isTouch)
        #expect(!keys.outcome(.option, isDown: true).isTouch)
        _ = keys.outcome(.option, isDown: false)
        #expect(keys.releases(.control), "the chord still releases the keyboard")
    }

    @Test func pasteGoesToTheMenusWhileWatching() {
        let keys = Router(pasteIsTheMacs: true)
        _ = keys.router.watch()
        _ = keys.down(.command)

        let paste = keys.outcome(.v, isDown: true)

        #expect(paste.steps == ["menus v↓"])
        #expect(!paste.isTouch, "Edit > Paste takes control itself")
    }

    @Test func watchLiftsWhatThePersonHeld() {
        let keys = Router()
        _ = keys.down(.shift)
        _ = keys.down(.a)

        let lifted = keys.router.watch()

        #expect(lifted.keys == [.a, .shift])
        #expect(keys.up(.a) == [], "its release goes nowhere")
        #expect(keys.up(.shift) == [])
    }

    @Test func takeOverKeepsTheModifiersThePersonHolds() {
        let keys = Router()
        _ = keys.router.watch()
        _ = keys.down(.shift)
        #expect(keys.outcome(.b, isDown: true).isTouch)

        let pressed = keys.router.takeOver(stillDown: [.shift])

        #expect(pressed == [.shift])
        #expect(keys.up(.b) == [], "the takeover key's release goes nowhere")
        #expect(keys.down(.c) == ["c↓"])
        #expect(keys.up(.c) == ["c↑"])
        #expect(keys.up(.shift) == ["shift↑"])
    }

    @Test func takeOverDropsModifiersNoLongerDown() {
        let keys = Router()
        _ = keys.router.watch()
        _ = keys.down(.shift)
        _ = keys.outcome(.b, isDown: true)

        #expect(keys.router.takeOver(stillDown: []).isEmpty)
        #expect(keys.up(.shift) == [])
    }

    // In PC Style Command is the router's to decide, and starts afresh after a takeover.
    @Test func takeOverLeavesCommandToTheRouter() {
        let keys = Router(style: .pc)
        _ = keys.router.watch()

        #expect(keys.router.takeOver(stillDown: [.command, .option]) == [.option])
    }

    @Test func countsKeysForTheGuest() {
        let keys = Router(pasteIsTheMacs: true)

        #expect(keys.outcome(.a, isDown: true).isTouch)
        #expect(!keys.outcome(.a, isDown: false).isTouch)
        #expect(!keys.outcome(.shift, isDown: true).isTouch)
        _ = keys.up(.shift)
        _ = keys.down(.command)
        #expect(!keys.outcome(.v, isDown: true).isTouch, "⌘V is the Mac's paste")
    }

    // Roadmap UI-13: a key the person holds as the agent resumes, as an IME key, repeats without taking the machine.
    @Test func aKeyHeldAcrossTheResumeNeverTakesControl() {
        let keys = Router()
        _ = keys.down(.lang1)

        _ = keys.router.watch()
        let repeated = keys.outcome(.lang1, isDown: true, isRepeat: true)
        let released = keys.outcome(.lang1, isDown: false)

        #expect(!repeated.isTouch && repeated.steps.isEmpty)
        #expect(!released.isTouch && released.steps.isEmpty)
        #expect(keys.outcome(.lang1, isDown: true).isTouch, "a new press takes it")
    }

    @Test(arguments: [ShortcutProfile.mac, .pc])
    func aModifierHeldAcrossTheResumeNeverTakesControl(style: ShortcutProfile) {
        let keys = Router(style: style)
        _ = keys.down(.command)
        _ = keys.down(.shift)

        _ = keys.router.watch()

        #expect(!keys.outcome(.command, isDown: false).isTouch, "no tap of a Command held before")
        #expect(!keys.outcome(.shift, isDown: false).isTouch)
    }

    // A capture's end while watching lets nothing up in the guest: it holds nothing of the person's.
    @Test func captureEndingWhileWatchingLiftsNothing() {
        let keys = Router()
        _ = keys.router.watch()
        _ = keys.down(.shift)
        _ = keys.down(.a)

        #expect(keys.router.captureEnded().isEmpty)
        #expect(keys.router.trackingBegan().isEmpty)
    }
}
