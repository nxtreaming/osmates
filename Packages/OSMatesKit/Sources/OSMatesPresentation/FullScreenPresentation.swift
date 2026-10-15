import Foundation

// Never `autoHideToolbar`: it needs an auto-hidden menu bar, and the guest would resize at each capture (ADR-0048).
public struct FullScreenPresentation: Hashable, Sendable {
    public enum Bar: Hashable, Sendable {
        case shown
        case autoHidden
        case hidden
    }

    public var isFullScreen: Bool
    public var menuBar: Bar
    public var dock: Bar
    // ⌘Tab reaches the guest without a permission; Apple allows it only with the Dock hidden (ADR-0054).
    public var disablesProcessSwitching: Bool

    public init(isFullScreen: Bool, isCaptured: Bool, takesCommandTab: Bool = false) {
        self.isFullScreen = isFullScreen
        switch (isFullScreen, isCaptured) {
        case (false, _):
            (menuBar, dock) = (.shown, .shown)
        case (true, true):
            (menuBar, dock) = (.hidden, .hidden)
        case (true, false):
            (menuBar, dock) = (.autoHidden, .autoHidden)
        }
        disablesProcessSwitching = takesCommandTab && isFullScreen && isCaptured
    }
}
