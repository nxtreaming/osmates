import AppKit

// Shows a machine's display, drawing a new image only when the frame count moves, and not at all while the window
// cannot be seen.
@MainActor
final class FramebufferView: NSView {
    private let display: MachineDisplay
    private var timer: Timer?
    private var shownFrame: UInt64?
    private var occlusion: (any NSObjectProtocol)?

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
        occlusion.map(NotificationCenter.default.removeObserver)
        occlusion = nil
        guard let window else {
            stop()
            return
        }
        occlusion = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.followVisibility() }
        }
        followVisibility()
    }

    private func followVisibility() {
        guard let window, window.occlusionState.contains(.visible) else {
            stop()
            return
        }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        let frame = display.frame
        guard frame != shownFrame || layer?.contents == nil else { return }
        layer?.contents = display.image()
        shownFrame = frame
    }
}
