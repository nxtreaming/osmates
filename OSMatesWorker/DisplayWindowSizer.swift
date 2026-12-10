import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// A window that sizes the display it shows, the machine's or one after the first: its requests at the end of a live
// resize and once any other change of its content settles, the frames it gives itself, and what the Mac's displays
// changing does to it (ADR-0044, ADR-0048, ADR-0170, ADR-0226).
@MainActor
final class DisplayWindowSizer {
    private(set) var sizing: DisplayWindowSizing
    private unowned let window: NSWindow
    // The runner's answer to a request; nil when a later one replaced it or nothing changed.
    private let ask: (DisplaySpec) async -> DisplayResizeResult?
    // The visible size a Debug worker's TestScreenSize gives the window (ADR-0170).
    private let feignedScreen: () -> DisplayWindowSizing.Size?
    private var settleTimer: Timer?
    private var screenChanges: ScreenChangeFollower?
    // Whether the window shows the display now, which a stopped machine's page does not.
    var showsDisplay: () -> Bool = { true }
    // The apps-only view sizes the display meanwhile, and the window asks for nothing (ADR-0249 point 3).
    private(set) var isHeld = false
    // The window takes a frame of its own choosing, as it follows a size the guest shows.
    private(set) var isResizing = false
    // The Mac's displays began to change, and settled with the window at its frame for them.
    var screensBegan: () -> Void = {}
    var screensSettled: () -> Void = {}
    // The size and scale of the screen a Debug worker's TestScreens gives the window in full screen, which it asks for
    // there in place of its own (ADR-0226).
    var feignedFullScreen: (size: DisplayWindowSizing.Size, scale: Int)?
    // Requests the runner has yet to answer.
    private var asking = 0
    // Setting it reports at once, as the window may show its display before the worker sets it (ADR-0245).
    var readingChanged: (DisplayWindowReading) -> Void = { _ in } {
        didSet {
            lastReading = nil
            report()
        }
    }
    private var lastReading: DisplayWindowReading?
    // A Debug worker's TestWindowScale, a mis-scale the release soak's display check must fail on (ADR-0245).
    private let feignedPointScale: () -> Int?

    init(
        window: NSWindow, sizing: DisplayWindowSizing, screens: any HostScreenChanges,
        feignedScreen: @escaping () -> DisplayWindowSizing.Size? = { nil },
        feignedPointScale: @escaping () -> Int? = { nil },
        ask: @escaping (DisplaySpec) async -> DisplayResizeResult?
    ) {
        self.window = window
        self.sizing = sizing
        self.feignedScreen = feignedScreen
        self.feignedPointScale = feignedPointScale
        self.ask = ask
        screenChanges = ScreenChangeFollower(
            changes: screens, began: { [weak self] in self?.screensChanging() },
            settled: { [weak self] in self?.settleScreens() })
    }

    var contentSize: DisplayWindowSizing.Size {
        if let feigned = feignedFullScreen, window.styleMask.contains(.fullScreen) {
            return feigned.size
        }
        let size = window.contentRect(forFrameRect: window.frame).size
        return DisplayWindowSizing.Size(width: size.width, height: size.height)
    }

    private var backingScale: Int {
        if let feigned = feignedFullScreen, window.styleMask.contains(.fullScreen) {
            return feigned.scale
        }
        return Int(window.backingScaleFactor)
    }

    // No change waits to settle and the runner answered every request: the display took the window's size.
    var isQuiet: Bool {
        settleTimer == nil && asking == 0
    }

    var screenSize: DisplayWindowSizing.Size? {
        let feigned = feignedScreen().map { NSRect(x: 0, y: 0, width: $0.width, height: $0.height) }
        guard let visible = feigned ?? (window.screen ?? NSScreen.main)?.visibleFrame else { return nil }
        let size = window.contentRect(forFrameRect: visible).size
        return DisplayWindowSizing.Size(width: size.width, height: size.height)
    }

    // A window without a saved frame takes its opening size, centred; a saved one may be on a screen of another scale.
    // Without `keepingSavedSize` a saved frame gives only the place: its size may be a shutdown console's (ADR-0245).
    func open(fittingFirst fits: Bool, keepingSavedSize: Bool = true) {
        if fits {
            let size = sizing.openingContentSize(screen: screenSize)
            window.setContentSize(NSSize(width: size.width, height: size.height))
            window.center()
        } else if !keepingSavedSize {
            let size = sizing.reopeningContentSize(screen: screenSize)
            resize(to: NSSize(width: size.width, height: size.height))
        }
        if let scale = window.screen?.backingScaleFactor {
            _ = sizing.screenScaleChanged(to: Int(scale), content: contentSize)
        }
        constrain()
        sizing.opened()
    }

    func shows(_ display: DisplaySpec) {
        guard !isHeld else { return }
        perform(sizing.shows(display, content: contentSize, screen: screenSize))
    }

    func hold() {
        isHeld = true
        settleTimer?.invalidate()
        settleTimer = nil
    }

    // The display the apps-only view left goes back to the window's size.
    func resume(showing display: DisplaySpec?) {
        guard isHeld else { return }
        isHeld = false
        if let display {
            sizing.takes(display)
        }
        guard follows else { return }
        perform(sizing.ask(for: contentSize))
    }

    private var follows: Bool {
        !isHeld && showsDisplay()
    }

    // The display's first size, which a window without a frame of its own opens at and one with a frame asks to
    // change to its own.
    func takesFirst(_ display: DisplaySpec, keepingFrame: Bool) {
        sizing.takes(display)
        guard keepingFrame else {
            let size = sizing.openingContentSize(screen: screenSize)
            sizing.keepsContent(size)
            resizing {
                window.setContentSize(NSSize(width: size.width, height: size.height))
                window.center()
            }
            return
        }
        guard follows else { return }
        perform(sizing.ask(for: contentSize))
    }

    // The frame that follows gives the content the size it had, which asks the display for nothing.
    func keepsContent(_ content: DisplayWindowSizing.Size) {
        sizing.keepsContent(content)
    }

    func scalingChanged(to scaling: DisplayWindowSizing.Scaling) {
        perform(sizing.scalingChanged(to: scaling, content: contentSize))
    }

    func liveResizeStarted() {
        sizing.liveResizeStarted()
    }

    func liveResizeEnded() {
        guard follows else { return }
        perform(sizing.liveResizeEnded(content: contentSize))
    }

    func contentChanged() {
        guard follows, let deadline = sizing.contentChanged(to: contentSize, at: .now) else { return }
        settleTimer?.invalidate()
        settleTimer = Timer.scheduledTimer(withTimeInterval: Self.seconds(deadline - .now), repeats: false) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.settleTimer = nil
                guard self.follows else { return }
                self.perform(self.sizing.settle(at: max(deadline, .now)))
            }
        }
    }

    func backingChanged() {
        guard follows else { return }
        perform(sizing.screenScaleChanged(to: backingScale, content: contentSize))
    }

    // In or out of full screen, where a feigned screen gives its own size and scale.
    func fullScreenChanged() {
        guard feignedFullScreen != nil else { return }
        backingChanged()
        contentChanged()
    }

    // A display came or went, or the lid closed with another attached: AppKit moves the window, and outside full
    // screen the window then fits its screen without asking the guest for a size (ADR-0170).
    private func screensChanging() {
        screensBegan()
        guard follows else { return }
        settleTimer?.invalidate()
        settleTimer = nil
        sizing.screensChanging(isFullScreen: window.styleMask.contains(.fullScreen))
    }

    private func settleScreens() {
        if follows {
            perform(sizing.screensSettled(content: contentSize, screen: screenSize))
        }
        screensSettled()
    }

    func perform(_ actions: [DisplayWindowSizing.Action]) {
        for action in actions {
            switch action {
            case .request(let display):
                asking += 1
                Task {
                    let result = await ask(display)
                    asking -= 1
                    guard case .failed? = result?.outcome, follows else { return }
                    perform(sizing.requestFailed(content: contentSize, screen: screenSize))
                }
            case .resizeWindow(let size):
                resize(to: NSSize(width: size.width, height: size.height))
            }
        }
        constrain()
        report()
    }

    private func pointScaled(_ size: NSSize) -> NSSize {
        guard let scale = feignedPointScale(), DisplaySpec.scales.contains(scale), scale != sizing.shown.scale else {
            return size
        }
        let factor = Double(sizing.shown.scale) / Double(scale)
        let drawn = NSSize(width: (size.width * factor).rounded(), height: (size.height * factor).rounded())
        sizing.keepsContent(DisplayWindowSizing.Size(width: drawn.width, height: drawn.height))
        return drawn
    }

    private func report() {
        let content = contentSize
        let reading = DisplayWindowReading(
            width: content.width, height: content.height, screenScale: backingScale, shown: sizing.shown)
        guard reading != lastReading else { return }
        lastReading = reading
        readingChanged(reading)
    }

    // Full screen keeps its size. The top left corner stays.
    private func resize(to content: NSSize) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: pointScaled(content)))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        if let visible = window.screen?.visibleFrame {
            frame.origin.x = min(max(frame.origin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
            frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
        }
        resizing { window.setFrame(frame, display: true) }
    }

    private func resizing(_ change: () -> Void) {
        isResizing = true
        defer { isResizing = false }
        change()
    }

    private func constrain() {
        let minimum = sizing.minimumContentSize
        let increments = sizing.resizeIncrements
        window.contentMinSize = NSSize(width: minimum.width, height: minimum.height)
        window.contentResizeIncrements = NSSize(width: increments.width, height: increments.height)
    }

    func stop() {
        settleTimer?.invalidate()
        settleTimer = nil
        screenChanges?.stop()
        screenChanges = nil
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return max(0, Double(seconds) + Double(attoseconds) / 1e18)
    }
}
