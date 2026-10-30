import AppKit

// The Mac's pointer, which Capture Pointer hides, holds still and places (ADR-0113). Points are in the global display
// space, whose origin is the main display's top left with y down; AppKit's screen space starts at the primary
// screen's bottom left with y up.
@MainActor
struct MacPointer {
    var location: () -> CGPoint?
    var warp: (CGPoint) -> Void
    // False holds the pointer still while the mouse's events keep their deltas.
    var associate: (Bool) -> Void
    var hide: () -> Void
    var unhide: () -> Void
    var primaryScreenHeight: () -> CGFloat?

    static let system = MacPointer(
        location: { CGEvent(source: nil)?.location },
        warp: { _ = CGWarpMouseCursorPosition($0) },
        associate: { _ = CGAssociateMouseAndMouseCursorPosition($0 ? 1 : 0) },
        hide: { NSCursor.hide() },
        unhide: { NSCursor.unhide() },
        primaryScreenHeight: { NSScreen.screens.first?.frame.maxY })
}
