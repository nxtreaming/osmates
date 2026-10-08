import AppKit

// Shows a machine's display, refreshed 30 times a second.
@MainActor
final class FramebufferView: NSView {
    private let display: MachineDisplay
    private var timer: Timer?

    init(display: MachineDisplay) {
        self.display = display
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        guard window != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func refresh() {
        layer?.contents = display.image()
    }
}
