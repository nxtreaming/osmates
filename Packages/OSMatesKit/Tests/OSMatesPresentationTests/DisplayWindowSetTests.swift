import OSMatesPresentation
import Testing

// A Windows machine's displays after the first each get a window once the guest sets them up (ADR-0188).
@Suite struct DisplayWindowSetTests {
    @Test func opensADisplaysWindowOnceTheGuestSetsItUp() {
        var set = DisplayWindowSet(count: 3)
        #expect(set.windows == [.shown, .waiting, .waiting], "display 0 is the machine's window")

        #expect(set.displayShown(2) == [.show(2)])
        #expect(set.displayShown(2).isEmpty, "a new size of a shown display opens nothing")
        #expect(set.windows == [.shown, .waiting, .shown])
    }

    @Test func ignoresTheFirstDisplayAndOnesItLacks() {
        var set = DisplayWindowSet(count: 2)
        #expect(set.displayShown(0).isEmpty && set.displayShown(2).isEmpty && set.displayShown(-1).isEmpty)
        #expect(set.personClosed(0).isEmpty && set.window(of: 0) == .shown)
        #expect(set.window(of: 5) == nil)
        #expect(DisplayWindowSet(count: 0).count == 1, "a machine has at least its window")
    }

    // The person's close holds while the guest keeps drawing; the Dock icon brings it back.
    @Test func thePersonsCloseHoldsUntilTheDockIcon() {
        var set = DisplayWindowSet(count: 4)
        _ = set.displayShown(1)
        _ = set.displayShown(3)

        #expect(set.personClosed(1) == [.hide(1)])
        #expect(set.personClosed(1).isEmpty)
        #expect(set.displayShown(1).isEmpty, "a new mode does not reopen it")
        #expect(set.personClosed(2).isEmpty, "display 2 has no window yet")

        #expect(set.personReopened() == [.show(1)], "only what the person closed")
        #expect(set.windows == [.shown, .shown, .waiting, .shown])
    }

    // The next run opens each display's window again when its guest sets the display up.
    @Test func aStopClosesEveryWindowForTheNextRun() {
        var set = DisplayWindowSet(count: 3)
        _ = set.displayShown(1)
        _ = set.displayShown(2)
        _ = set.personClosed(2)

        #expect(set.machineStopped() == [.hide(1)], "the closed one is hidden already")
        #expect(set.windows == [.shown, .waiting, .waiting])
        #expect(set.personReopened().isEmpty)
        #expect(set.displayShown(2) == [.show(2)])
    }
}
