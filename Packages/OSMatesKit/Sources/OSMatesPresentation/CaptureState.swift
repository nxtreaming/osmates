import Foundation

// Only the person's release takes the focus off the display, so capture returns after a focus loss (ADR-0048).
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
    private var noticeIsDue = true

    public init() {}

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

    public mutating func focusChanged(displayHasFocus: Bool) -> Change {
        update { $0.displayHasFocus = displayHasFocus }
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
            defer { noticeIsDue = false }
            return .captured(showsNotice: noticeIsDue)
        case (true, false):
            return .released
        default:
            return .none
        }
    }
}
