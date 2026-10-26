import Foundation

// Only the person's release takes the focus off the display, so capture returns after a focus loss (ADR-0048). A window
// opened in the background opens released and takes no keys until the person comes to it (ADR-0074).
public struct CaptureState: Hashable, Sendable {
    public enum Change: Hashable, Sendable {
        case none
        case captured(showsNotice: Bool)
        case released
    }

    public enum MenuItem: Hashable, Sendable {
        case captureKeyboard
        case releaseKeyboard
    }

    public private(set) var displayHasFocus = false
    public private(set) var windowIsKey = false
    public private(set) var machineTakesInput = false
    // The person came to the window: they asked for it, or pressed a button in it while it was key.
    public private(set) var isAttended: Bool
    private var noticeIsDue = true
    // While an agent drives, the window says how to take control instead, and the capture notice waits for the first
    // capture after the person took it (ADR-0085).
    public var isWatching = false {
        didSet {
            if isWatching {
                noticeIsDue = true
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
        update { $0.windowIsKey = windowIsKey }
    }

    public mutating func machineChanged(takesInput: Bool) -> Change {
        update { $0.machineTakesInput = takesInput }
    }

    // The chord or the menu; the window moves the focus to the display's area.
    public mutating func personReleases() -> Change {
        let change = update { $0.displayHasFocus = false }
        if change == .released {
            noticeIsDue = true
        }
        return change
    }

    // Whether a click into the display of the key window captures; the click that makes the window key only does that,
    // which the window's input capture keeps from the guest.
    public var clickCaptures: Bool {
        !displayHasFocus && machineTakesInput
    }

    private mutating func update(_ body: (inout CaptureState) -> Void) -> Change {
        let before = isCaptured
        body(&self)
        switch (before, isCaptured) {
        case (false, true):
            guard !isWatching else { return .captured(showsNotice: false) }
            defer { noticeIsDue = false }
            return .captured(showsNotice: noticeIsDue)
        case (true, false):
            return .released
        default:
            return .none
        }
    }
}
