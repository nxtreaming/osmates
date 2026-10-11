import AppKit

// Shows a machine's display, drawing a new image only when the frame count moves, and not at all while the window
// cannot be seen. It sizes its window as `DisplayWindowSizing` decides, and letterboxes the frame meanwhile.
@MainActor
final class FramebufferView: NSView {
    private let display: MachineDisplay
    private var sizing: DisplayWindowSizing
    private let requestDisplay: @Sendable (_ width: Int, _ height: Int) -> Void
    private var timer: Timer?
    private var settleTimer: Timer?
    private var shownFrame: UInt64?
    private var shownFramebuffer: (width: Int, height: Int, isGPU: Bool)?
    private var occlusion: (any NSObjectProtocol)?
    private var hasOpened = false

    init(
        display: MachineDisplay, sizing: DisplayWindowSizing,
        requestDisplay: @escaping @Sendable (_ width: Int, _ height: Int) -> Void
    ) {
        self.display = display
        self.sizing = sizing
        self.requestDisplay = requestDisplay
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
        constrain(window)
        if !hasOpened {
            hasOpened = true
            perform(sizing.opened(content: contentSize(of: window)))
        }
        occlusion = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.followVisibility() }
        }
        followVisibility()
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        sizing.liveResizeStarted()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        guard let window else { return }
        perform(sizing.liveResizeEnded(content: contentSize(of: window)))
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard hasOpened, let window,
            let deadline = sizing.contentChanged(to: contentSize(of: window), at: .now)
        else { return }
        settleTimer?.invalidate()
        settleTimer = Timer.scheduledTimer(
            withTimeInterval: Self.seconds(deadline - .now), repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.settle(at: deadline) }
        }
    }

    private func settle(at deadline: ContinuousClock.Instant) {
        perform(sizing.settle(at: max(deadline, .now)))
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
        followDisplay()
        let frame = display.frame
        guard frame != shownFrame || layer?.contents == nil else { return }
        layer?.contents = display.image()
        shownFrame = frame
    }

    // A new size or scale of the display sets the window, as the sizing has it.
    private func followDisplay() {
        guard let window else { return }
        let scale = display.scale
        if scale != sizing.scale {
            perform(sizing.scaleChanged(to: scale, content: contentSize(of: window), screen: screenSize(for: window)))
        }
        guard let shown = display.shownFramebuffer,
            shownFramebuffer.map({ $0 != shown }) ?? true
        else { return }
        shownFramebuffer = shown
        perform(
            sizing.shows(
                width: shown.width, height: shown.height, isGPU: shown.isGPU, content: contentSize(of: window),
                screen: screenSize(for: window)))
    }

    private func perform(_ actions: [DisplayWindowSizing.Action]) {
        for action in actions {
            switch action {
            case .request(let width, let height):
                requestDisplay(width, height)
            case .resizeWindow(let size):
                resize(to: NSSize(width: size.width, height: size.height))
            }
        }
        if let window { constrain(window) }
    }

    // Full screen keeps its size: the frame letterboxes there.
    private func resize(to content: NSSize) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        if let visible = window.screen?.visibleFrame {
            frame.origin.x = min(max(frame.origin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
            frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
        }
        window.setFrame(frame, display: true)
    }

    private func constrain(_ window: NSWindow) {
        let minimum = sizing.minimumContentSize
        let increments = sizing.resizeIncrements
        window.contentMinSize = NSSize(width: minimum.width, height: minimum.height)
        window.contentResizeIncrements = NSSize(width: increments.width, height: increments.height)
    }

    private func contentSize(of window: NSWindow) -> DisplayWindowSizing.Size {
        let size = window.contentRect(forFrameRect: window.frame).size
        return DisplayWindowSizing.Size(width: size.width, height: size.height)
    }

    private func screenSize(for window: NSWindow) -> DisplayWindowSizing.Size? {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return nil }
        let size = window.contentRect(forFrameRect: visible).size
        return DisplayWindowSizing.Size(width: size.width, height: size.height)
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return max(0, Double(seconds) + Double(attoseconds) / 1e18)
    }
}
