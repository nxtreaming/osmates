import AppKit
import OSMatesDomain
import OSMatesHypervisor

// The window that shows a machine's display. Closing it only hides it: the machine keeps running, and agents still
// capture and control it (spike S1).
final class MachineWindow: NSWindowController, NSWindowDelegate {
    // With `sizing`, an engine machine's window opens as it says and its view sizes it (ADR-0044); without it, a
    // Virtualization.framework window keeps the display's proportions, as its view maps its bounds onto the whole
    // display (ADR-0011).
    init(showing view: NSView, for spec: VirtualMachineSpec, sizing: DisplayWindowSizing? = nil) {
        let size: NSSize
        if let sizing {
            let screen = NSScreen.main.map {
                NSWindow.contentRect(forFrameRect: $0.visibleFrame, styleMask: Self.style)
            }
            let opening = sizing.openingContentSize(
                screen: screen.map { DisplayWindowSizing.Size(width: $0.width, height: $0.height) })
            size = NSSize(width: opening.width, height: opening.height)
        } else {
            size = Self.contentSize(for: spec.display)
        }
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: Self.style, backing: .buffered, defer: false)
        window.title = spec.name
        if sizing == nil {
            window.contentAspectRatio = size
        }
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.center()
        window.initialFirstResponder = view
        super.init(window: window)
        window.delegate = self
    }

    private static let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // Without taking the focus from the app the person is using.
    func show() {
        window?.orderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    // One point per guest pixel, scaled down to fit the main screen.
    private static func contentSize(for display: DisplaySpec?) -> NSSize {
        let size = NSSize(width: display?.width ?? 1024, height: display?.height ?? 768)
        guard let visible = NSScreen.main?.visibleFrame else { return size }
        let scale = min(
            1, DisplayWindowSizing.screenShare * visible.width / size.width,
            DisplayWindowSizing.screenShare * visible.height / size.height)
        return NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }
}
