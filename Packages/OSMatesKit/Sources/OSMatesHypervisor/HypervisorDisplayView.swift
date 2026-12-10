import AppKit
import OSMatesScanout

// The engine's display view as the machine's window sees it.
@MainActor
public protocol HypervisorDisplayView: NSView {
    // While an agent drives the machine the guest's pointer is the agent's, so the Mac's shows over the display
    // (ADR-0085).
    var showsMacPointer: Bool { get set }
    // Capture Pointer: the Mac's pointer stays hidden at the display's centre, and its motion, buttons and wheel go to
    // the relative mouse (ADR-0113). A hold begins only while the view shows a display, which its result says.
    func holdPointer(_ holds: Bool) -> Bool
    func recentrePointer()
    // What the worker tells the view of the machine's other display windows (ADR-0226).
    var hooks: DisplayWindowHooks { get }
    // Another view of the whole display and the same input, for the desktop window of the apps-only view (ADR-0249
    // point 14).
    func companion() -> any HypervisorDisplayView
    // The display's frames as IOSurfaces for app windows, the same for every call (ADR-0249 point 7).
    func surfaces() -> any DisplaySurfaces
    // The person's pointer from the app windows, through the view's input, the same for every call (ADR-0249 point
    // 11).
    func pointer() -> DisplayPointer
}
