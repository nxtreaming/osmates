import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// Capture Pointer: the pointer is held while the keyboard is captured and the person asked for it; any release ends
// the request, and only the person asks again (ADR-0113).
extension CaptureStateTests {
    func captured() -> CaptureState {
        var state = running()
        _ = state.focusChanged(displayHasFocus: true)
        return state
    }

    @Test func capturingThePointerCapturesTheKeyboard() {
        var state = running()
        #expect(state.personCapturesPointer() == .none, "until the display has the focus")
        #expect(state.focusChanged(displayHasFocus: true) == .pointerHeld(showsNotice: true))
        #expect(state.isCaptured && state.holdsPointer && state.pointerMenuItem == .releasePointer)
        #expect(state.menuItem == .releaseKeyboard)
    }

    @Test func theChordReleasesBoth() {
        var state = captured()
        _ = state.personCapturesPointer()

        #expect(state.personReleases() == .released)

        #expect(!state.holdsPointer && !state.pointerIsWanted)
        #expect(state.focusChanged(displayHasFocus: true) == .captured(showsNotice: true), "the keyboard only")
    }

    @Test func releasePointerKeepsTheKeyboard() {
        var state = captured()
        _ = state.personCapturesPointer()

        #expect(state.personReleasesPointer() == .pointerReleased)
        #expect(state.isCaptured && !state.holdsPointer && state.pointerMenuItem == .capturePointer)
    }

    @Test func focusLossEndsTheHoldAndItsWish() {
        var state = captured()
        _ = state.personCapturesPointer()

        #expect(state.focusChanged(displayHasFocus: false) == .released)
        #expect(state.focusChanged(displayHasFocus: true) == .captured(showsNotice: false), "the keyboard comes back")
        #expect(!state.holdsPointer)
    }

    // ⌘Tab away and back: the pointer stays the Mac's until ⌃⌘P or the menu.
    @Test func resigningKeyEndsTheHold() {
        var state = captured()
        _ = state.personCapturesPointer()

        #expect(state.keyChanged(windowIsKey: false) == .released)
        #expect(state.keyChanged(windowIsKey: true) == .captured(showsNotice: false))
        #expect(!state.holdsPointer)
    }

    @Test func pauseEndsTheHold() {
        var state = captured()
        _ = state.personCapturesPointer()

        #expect(state.machineChanged(takesInput: false) == .released)
        #expect(state.machineChanged(takesInput: true) == .captured(showsNotice: false))
        #expect(!state.holdsPointer)
    }

    @Test func watchingEndsTheHold() {
        var state = captured()
        _ = state.personCapturesPointer()

        #expect(state.watchingBegan() == .pointerReleased)

        #expect(!state.holdsPointer && !state.pointerIsWanted)
        #expect(state.watchingEnded() == .none, "the request ended with the hold")
    }

    // The window takes control first; the hold starts once watching ends.
    @Test func capturePointerWhileWatchingHoldsOnceWatchingEnds() {
        var state = captured()
        #expect(state.watchingBegan() == .none)

        #expect(state.personCapturesPointer() == .none)
        #expect(!state.holdsPointer)
        #expect(state.watchingEnded() == .pointerHeld(showsNotice: true))
        #expect(state.holdsPointer)
    }

    @Test func theNoticeShowsAtEachCapturePointer() {
        var state = captured()
        #expect(state.personCapturesPointer() == .pointerHeld(showsNotice: true))
        _ = state.personReleasesPointer()
        #expect(state.personCapturesPointer() == .pointerHeld(showsNotice: true))
        _ = state.keyChanged(windowIsKey: false)
        #expect(state.keyChanged(windowIsKey: true) == .captured(showsNotice: false), "not when capture returns")
    }
}

extension MachineCommandsTests {
    @Test func onlyEngineWindowsOfWindowsAndLinuxCaptureThePointer() {
        #expect(MachineTraits(engine: .hypervisor, system: .windows).capturesPointer)
        #expect(MachineTraits(engine: .hypervisor, system: .linux).capturesPointer)
        #expect(!MachineTraits(engine: .virtualization, system: .linux).capturesPointer)
        #expect(!MachineTraits(engine: .virtualization, system: .macOS).capturesPointer)
    }
}
