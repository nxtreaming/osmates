import AppKit
import SwiftUI

// Whether some of the view's window is on screen, with another window or app in front too. A hidden, minimized or
// wholly covered window is not, nor one on a locked screen or a sleeping display.
struct WindowVisibility: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> WindowVisibilityView {
        WindowVisibilityView()
    }

    func updateNSView(_ view: WindowVisibilityView, context: Context) {
        view.changed = { visible in
            if isVisible != visible {
                isVisible = visible
            }
        }
    }
}

final class WindowVisibilityView: NSView {
    var changed: (Bool) -> Void = { _ in }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default
        if let window {
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        if let newWindow {
            center.addObserver(
                self, selector: #selector(occlusionChanged), name: NSWindow.didChangeOcclusionStateNotification,
                object: newWindow)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // SwiftUI moves the view while it updates, when the state may not change.
        Task { [weak self] in self?.report() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    @objc private func occlusionChanged(_ notification: Notification) {
        report()
    }

    private func report() {
        changed(window?.occlusionState.contains(.visible) == true)
    }
}

extension View {
    public func trackingWindowVisibility(_ isVisible: Binding<Bool>) -> some View {
        background(WindowVisibility(isVisible: isVisible))
    }
}
