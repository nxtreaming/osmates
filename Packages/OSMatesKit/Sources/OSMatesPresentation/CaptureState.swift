import Foundation

// Only the person's release takes the focus off the display, so capture returns after a focus loss (ADR-0048). A window
// opened in the background opens released and takes no keys until the person comes to it (ADR-0074). Any release ends
// Capture Pointer's request, and only the person asks again (ADR-0113).
public struct CaptureState: Hashable, Sendable {
    // `announces`: VoiceOver hears how to release at the first capture and after the person's release.
    public enum Change: Hashable, Sendable {
        case none
        case captured(announces: Bool)
        case released
        // The keyboard is captured too.
        case pointerHeld(announces: Bool)
        // The keyboard stays captured.
        case pointerReleased
    }

    // What the window's subtitle says of the capture (ADR-0048).
    public enum Cue: Hashable, Sendable {
        // How to release the keyboard.
        case keyboard
        // How to release the pointer and the keyboard.
        case pointer
        // A window the person has not come to: how to type in it (ADR-0074).
        case clickToType
    }

    public enum MenuItem: Hashable, Sendable {
        case captureKeyboard
        case releaseKeyboard
        case capturePointer
        case releasePointer
    }

    public private(set) var displayHasFocus = false
    public private(set) var windowIsKey = false
    public private(set) var machineTakesInput = false
    // The person came to the window: they asked for it, or pressed a button in it while it was key.
    public private(set) var isAttended: Bool
    private var announcementIsDue = true
    public private(set) var pointerIsWanted = false
    private var pointerAnnouncementIsDue = false
    // While an agent drives, the window says how to take control instead, and the capture's announcement waits for the
    // first capture after the person took it (ADR-0085). An agent that starts to drive ends the pointer's hold.
    public private(set) var isWatching = false {
        didSet {
            if isWatching {
                announcementIsDue = true
                pointerIsWanted = false
            }
        }
    }

    public init(attended: Bool = true) {
        isAttended = attended
    }

    public var isCaptured: Bool {
        displayHasFocus && windowIsKey && machineTakesInput
    }

    public var menuItem: MenuItem {
        isCaptured ? .releaseKeyboard : .captureKeyboard
    }

    // Not while an agent drives: Capture Pointer then takes control first, and the hold starts once watching ends.
    public var holdsPointer: Bool {
        isCaptured && pointerIsWanted && !isWatching
    }

    public var pointerMenuItem: MenuItem {
        holdsPointer ? .releasePointer : .capturePointer
    }

    // Nothing while an agent drives: the person's keys reach no guest then, and the lease has the subtitle (ADR-0085).
    public var cue: Cue? {
        if holdsPointer { return .pointer }
        if isCaptured, !isWatching { return .keyboard }
        return dropsKeys ? .clickToType : nil
    }

    // Capture Keyboard has something to do.
    public var canCapture: Bool {
        !isCaptured && machineTakesInput
    }

    public var opensWithDisplayFocus: Bool {
        isAttended
    }

    // Keys meant for another app reach neither the guest nor the window's menus.
    public var dropsKeys: Bool {
        !isAttended
    }

    // Only the person gives the display the focus: a click into it, Capture Keyboard or osmatesd's showWindow.
    public mutating func focusChanged(displayHasFocus: Bool) -> Change {
        update {
            $0.displayHasFocus = displayHasFocus
            $0.isAttended = $0.isAttended || displayHasFocus
            $0.pointerIsWanted = $0.pointerIsWanted && displayHasFocus
        }
    }

    // The mouse down that makes the window key only does that.
    public mutating func mouseDown(inKeyWindow: Bool) {
        if inKeyWindow {
            isAttended = true
        }
    }

    // A click on the Dock icon, or Capture Keyboard.
    public mutating func personCame() {
        isAttended = true
    }

    // osmatesd's showWindow; true when the window had no attention, so the display takes the focus too.
    public mutating func shownForThePerson() -> Bool {
        defer { isAttended = true }
        return !isAttended
    }

    public mutating func keyChanged(windowIsKey: Bool) -> Change {
        update {
            $0.windowIsKey = windowIsKey
            $0.pointerIsWanted = $0.pointerIsWanted && windowIsKey
        }
    }

    public mutating func machineChanged(takesInput: Bool) -> Change {
        update {
            $0.machineTakesInput = takesInput
            $0.pointerIsWanted = $0.pointerIsWanted && takesInput
        }
    }

    // The chord or the menu; the window moves the focus to the display's area.
    public mutating func personReleases() -> Change {
        let change = update {
            $0.displayHasFocus = false
            $0.pointerIsWanted = false
        }
        if change == .released {
            announcementIsDue = true
        }
        return change
    }

    // Machine > Capture Pointer or ⌃⌘P; the window gives the display the focus.
    public mutating func personCapturesPointer() -> Change {
        update {
            $0.pointerIsWanted = true
            $0.pointerAnnouncementIsDue = true
            $0.isAttended = true
        }
    }

    // Machine > Release Pointer, or a hold the view could not begin: the keyboard stays captured.
    public mutating func personReleasesPointer() -> Change {
        update { $0.pointerIsWanted = false }
    }

    public mutating func watchingBegan() -> Change {
        update { $0.isWatching = true }
    }

    // The person took the machine from an agent: a hold they asked for meanwhile starts now.
    public mutating func watchingEnded() -> Change {
        update { $0.isWatching = false }
    }

    // Whether a click into the display of the key window captures; the click that makes the window key only does that,
    // which the window's input capture keeps from the guest.
    public var clickCaptures: Bool {
        !displayHasFocus && machineTakesInput
    }

    private mutating func update(_ body: (inout CaptureState) -> Void) -> Change {
        let before = (captured: isCaptured, holds: holdsPointer)
        body(&self)
        switch (before.captured, isCaptured, before.holds, holdsPointer) {
        case (_, true, false, true):
            defer { (pointerAnnouncementIsDue, announcementIsDue) = (false, false) }
            return .pointerHeld(announces: pointerAnnouncementIsDue)
        case (false, true, _, _):
            guard !isWatching else { return .captured(announces: false) }
            defer { announcementIsDue = false }
            return .captured(announces: announcementIsDue)
        case (true, false, _, _):
            return .released
        case (true, true, true, false):
            return .pointerReleased
        default:
            return .none
        }
    }
}
