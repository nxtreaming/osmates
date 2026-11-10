import CoreGraphics

// A window of the session's window list, front to back.
public struct ScreenWindow: Hashable, Sendable {
    public var owner: String
    public var layer: Int
    public var frame: CGRect

    public init(owner: String, layer: Int, frame: CGRect) {
        self.owner = owner
        self.layer = layer
        self.frame = frame
    }
}

// The lock screen: a window of loginwindow at the shielding level or above that covers the display, the rule the
// agent's accessibility tree locks by (ADR-0081 point 8).
public func isLockScreen(_ windows: [ScreenWindow], display: CGRect, shieldingLevel: Int) -> Bool {
    windows.contains { window in
        window.owner == "loginwindow" && window.layer >= shieldingLevel
            && window.frame.minX <= display.minX + 0.5 && window.frame.minY <= display.minY + 0.5
            && window.frame.maxX >= display.maxX - 0.5 && window.frame.maxY >= display.maxY - 0.5
    }
}
