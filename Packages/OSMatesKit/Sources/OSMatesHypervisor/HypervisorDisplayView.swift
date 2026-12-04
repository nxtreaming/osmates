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
    #if DEBUG
        // Another view of the same display, for the Debug worker's app window spike (ADR-0202).
        func companion(_ cut: DisplayCut) -> any DisplayCompanionView
    #endif
}
