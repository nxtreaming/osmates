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

    public init(isFullScreen: Bool, isCaptured: Bool) {
        self.isFullScreen = isFullScreen
        switch (isFullScreen, isCaptured) {
        case (false, _):
            (menuBar, dock) = (.shown, .shown)
        case (true, true):
            (menuBar, dock) = (.hidden, .hidden)
        case (true, false):
            (menuBar, dock) = (.autoHidden, .autoHidden)
        }
    }
}
