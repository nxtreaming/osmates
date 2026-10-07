import AppKit
import OSMatesDomain

/// The window that shows a machine's display. Closing it only hides it: the machine keeps running, and agents
/// still capture and control it (spike S1).
final class MachineWindow: NSWindowController, NSWindowDelegate {
    /// The largest share of the screen a new window takes.
    private static let maximumScreenShare = 0.8

    init(showing view: NSView, for spec: VirtualMachineSpec) {
        let size = Self.contentSize(for: spec.display)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = spec.name
        window.contentView = view
        // The view maps its bounds onto the whole display, so the window keeps the display's proportions.
        window.contentAspectRatio = size
        window.isReleasedWhenClosed = false
        window.center()
        window.initialFirstResponder = view
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    /// Shows the window without taking the focus from the app the person is using.
    func show() {
        window?.orderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    /// One point per guest pixel, scaled down to fit the main screen.
    private static func contentSize(for display: DisplaySpec?) -> NSSize {
        let size = NSSize(width: display?.width ?? 1024, height: display?.height ?? 768)
        guard let visible = NSScreen.main?.visibleFrame else { return size }
        let scale = min(
            1, maximumScreenShare * visible.width / size.width, maximumScreenShare * visible.height / size.height)
        return NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }
}
