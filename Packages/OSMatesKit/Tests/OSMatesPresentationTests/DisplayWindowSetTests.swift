import OSMatesPresentation
import Testing

// A machine's displays after the first each get a window once the guest sets them up (ADR-0188), while their ports
// are connected (ADR-0226).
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
        #expect(set.personClosed(0).isEmpty && set.windows == [.shown, .waiting])
        #expect(DisplayWindowSet(count: 0).windows == [.shown], "a machine has at least its window")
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

    // Full Screen on All Displays opens the closed windows of the displays it puts on screens, and no other.
    @Test func fullScreenOnAllDisplaysReopensItsDisplaysOnly() {
        var set = DisplayWindowSet(count: 4)
        for display in 1...3 {
            _ = set.displayShown(display)
            _ = set.personClosed(display)
        }
        #expect(set.personReopened([0, 1, 3]) == [.show(1), .show(3)])
        #expect(set.windows == [.shown, .shown, .closed, .shown])
        #expect(set.personReopened([1]).isEmpty)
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

    // A port that loses its monitor hides its window; its next connection opens it once the guest sets it up again.
    @Test func aDisconnectedPortHidesItsWindow() {
        var set = DisplayWindowSet(count: 4)
        _ = set.displayShown(1)
        _ = set.displayShown(2)
        _ = set.personClosed(2)

        #expect(set.displayDisconnected(1) == [.hide(1)])
        #expect(set.displayDisconnected(2).isEmpty, "the closed one is hidden already")
        #expect(set.displayDisconnected(1).isEmpty)
        #expect(set.displayShown(1).isEmpty, "a port without a monitor opens nothing")
        #expect(set.personReopened().isEmpty, "the Dock icon brings back no disconnected display")
        #expect(set.windows == [.shown, .disconnected, .disconnected, .waiting])

        #expect(set.displayConnected(1).isEmpty, "it opens once the guest sets it up")
        #expect(set.displayShown(1) == [.show(1)])
        #expect(set.machineStopped() == [.hide(1)])
        #expect(set.windows == [.shown, .waiting, .disconnected, .waiting])
        #expect(set.displayDisconnected(0).isEmpty, "display 0 is the machine's window")
    }
}
