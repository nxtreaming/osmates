import AppKit
import OSMatesDomain

// A machine's display after the first, which a window of its own shows (ADR-0188), on either engine: its view, the
// sizes the guest draws it at, whether a monitor is connected to its port, and whether the guest takes the pointer
// through it (ADR-0226).
@MainActor
public struct DisplayWindowSource {
    public let index: Int
    public let view: NSView
    // The view in it that takes the focus and the person's pointer: the view itself on the engine, and the view under
    // the scanout on Apple Virtualization.
    public let focusView: NSView
    public let hooks: DisplayWindowHooks
    // While an agent drives, the Mac's arrow shows over the display (ADR-0085).
    public let showsMacPointer: @MainActor (Bool) -> Void
    // Whether the guest takes the pointer through the display now; a drag from another window goes on only into one
    // that does.
    public let takesPointer: @MainActor () -> Bool
    // `shown` runs on the main actor with each size the guest draws the display at, and the scale the host gave it, the
    // first when it sets the display up, and at once with the size it has.
    public let follow: (_ shown: @escaping @MainActor (DisplaySpec) -> Void) -> Void
    // `changed` runs on the main actor with each change of the port's connection, and at once with what it is.
    public let followConnection: (_ changed: @escaping @MainActor (_ isConnected: Bool) -> Void) -> Void

    public init(
        index: Int, view: NSView, focusView: NSView? = nil, hooks: DisplayWindowHooks,
        showsMacPointer: @escaping @MainActor (Bool) -> Void,
        takesPointer: @escaping @MainActor () -> Bool,
        follow: @escaping (_ shown: @escaping @MainActor (DisplaySpec) -> Void) -> Void,
        followConnection: @escaping (_ changed: @escaping @MainActor (_ isConnected: Bool) -> Void) -> Void
    ) {
        self.index = index
        self.view = view
        self.focusView = focusView ?? view
        self.hooks = hooks
        self.showsMacPointer = showsMacPointer
        self.takesPointer = takesPointer
        self.follow = follow
        self.followConnection = followConnection
    }
}

// What the worker tells a display's view of the machine's other windows, so that the guest is one desktop across them,
// and what it hears of the view's cursor (ADR-0226).
@MainActor
public final class DisplayWindowHooks {
    // The display and pixel under a point of the screens among the machine's other display windows, where a drag that
    // leaves the view's window goes on; nil over none.
    public var siblingPoint: ((CGPoint) -> DisplayPoint?)?
    // Whether a click that makes the view's window key reaches the guest too: when another of the machine's windows
    // was key.
    public var takesFirstClick: (() -> Bool)?
    // The person's pointer moved over the display while the guest takes none through it.
    public var pointerRefused: ((DisplayPointerAccess) -> Void)?
    // Whether the guest takes the pointer through the display changed.
    public var pointerAccessChanged: ((DisplayPointerAccess) -> Void)?
    // The view put the guest's cursor shape on the Mac's pointer, for a Debug worker's TestCursorLog (ADR-0226).
    public var cursorSet: ((NSCursor, GuestCursorShape) -> Void)?

    public init() {}
}
