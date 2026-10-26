import AppKit

// The engine's display view as the machine's window sees it.
@MainActor
public protocol HypervisorDisplayView: NSView {
    // While an agent drives the machine the guest's pointer is the agent's, so the Mac's shows over the display
    // (ADR-0085).
    var showsMacPointer: Bool { get set }
}
