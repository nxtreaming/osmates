import AppKit

// Shows a machine's ramfb framebuffer, refreshed 30 times a second.
@MainActor
final class FramebufferView: NSView {
    private let ramfb: Ramfb
    private var timer: Timer?

    init(ramfb: Ramfb) {
        self.ramfb = ramfb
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
        layer?.contents = ramfb.image()
    }
}
