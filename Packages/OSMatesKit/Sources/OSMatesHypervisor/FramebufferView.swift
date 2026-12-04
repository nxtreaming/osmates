import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesScanout
import QuartzCore
import UniformTypeIdentifiers
import os

// Draws only when something new waits, at the screen's rate while the guest draws (ADR-0189), and not at all while
// nobody sees it (ADR-0048). An accelerated GPU's scanout shows on a Metal layer over the frame, which its presenter
// draws at the same pace; the ramfb and the 2D GPU's scanout are images (ADR-0157). The Mac's pointer wears the guest's
// cursor over the picture, which then leaves the cursor out (ADR-0226).
@MainActor
final class FramebufferView: NSView, NSDraggingSource, NSFilePromiseProviderDelegate, HypervisorDisplayView {
    private let display: MachineDisplay
    // Which of the machine's displays it shows, which its points name (ADR-0226).
    let index: Int
    let input: @Sendable (WindowInput) -> Void
    // The tablet's wheel resolution, or with true the mouse's.
    private let wheelResolution: @Sendable (_ ofMouse: Bool) -> USBInput.WheelResolution
    private let guestCursor: @Sendable () -> DisplayPoint?
    // The guest's cursor shape the machine's displays share, what the view shows of it, and the Mac's cursor made from
    // it at the view's scale (ADR-0226).
    private let cursorShapes: GuestCursorShapes?
    private var cursorWatch: Int?
    private var shape: GuestCursorShape?
    private var pointerPlace = PointerPlace.elsewhere
    private var look = GuestCursor.Look(pointer: .hidden, drawsCursorIn: true)
    private var madeCursor: (serial: UInt64, pixelsPerPoint: Double, cursor: NSCursor)?
    private let macPointer: MacPointer
    private let dropFiles: FileDropHandler?
    nonisolated private let dragOut: FileDragOut?
    private var link: CADisplayLink?
    private var sampler: Timer?
    private var schedule = RedrawSchedule()
    private var pacing = FramePacing(clock: ContinuousClock())
    private var loggedRange: FramePacing<ContinuousClock>.Range?
    private var shownFrame: FrameID?
    private var shownFramebuffer: (width: Int, height: Int, isGPU: Bool)?
    // The accelerated GPU's layer, made once the GPU shows, and the GPU it presents.
    private(set) var scanout: (view: ScanoutView, source: ObjectIdentifier)?
    private var occlusion: (any NSObjectProtocol)?
    private var windowObservers: [any NSObjectProtocol] = []
    // The person's buttons down in the guest, the wheel's part of a unit, and the drag off the view.
    private var pressed: Set<MouseButton> = []
    private var scrolled = ScrollAccumulator()
    // Where a pinch that sent a step is, until its end goes.
    private var pinching: DisplayPoint?
    // Capture Pointer: where the Mac's pointer was, the mouse's buttons down, and the motion's part of a pixel.
    private(set) var holdsPointer = false
    private var heldFrom: CGPoint?
    private var heldButtons: Set<MouseButton> = []
    private var heldMotion = (x: 0.0, y: 0.0)
    // macOS adds a warp's distance to the next move's deltas: where the view last warped the pointer, and the distance
    // not yet taken off, in points with y down.
    private var warpedTo: CGPoint?
    private var warpedBy = (x: 0.0, y: 0.0)
    private var leaving = Leaving.inside
    private var lastDrag: NSEvent?
    // Each drag off the view asks anew; an answer to one before is let go.
    private var asked = 0
    // Whether the guest takes the pointer through this display, and why not (ADR-0226).
    private var access = DisplayPointerAccess.takes
    // What the worker tells it of the machine's other windows (ADR-0226).
    let hooks = DisplayWindowHooks()
    nonisolated private let promises = OperationQueue()
    #if DEBUG
        // A companion of the window's view, for the app window spike (ADR-0202).
        private var isCompanion = false
        private var companionToken: Int?
        private var keyer: KeyColour?
        // How far ahead of the step the display link's frame shows.
        private var target = Duration.zero
        var cut = DisplayCut.whole {
            didSet {
                guard cut != oldValue else { return }
                applyCut()
            }
        }
        var onShown: ((ShownFrame) -> Void)?
    #endif

    private enum Leaving {
        case inside, asking, declined, dragging
    }

    // Where the Mac's pointer is, in the active app: over the picture, over the bars beside it, or elsewhere.
    private enum PointerPlace {
        case picture, bars, elsewhere
    }

    init(
        display: MachineDisplay, index: Int = 0, input: @escaping @Sendable (WindowInput) -> Void,
        wheelResolution: @escaping @Sendable (_ ofMouse: Bool) -> USBInput.WheelResolution = { _ in .whole },
        guestCursor: @escaping @Sendable () -> DisplayPoint? = { nil }, cursorShapes: GuestCursorShapes? = nil,
        macPointer: MacPointer = .system, dropFiles: FileDropHandler? = nil, dragOut: FileDragOut? = nil
    ) {
        self.display = display
        self.index = index
        self.input = input
        self.wheelResolution = wheelResolution
        self.guestCursor = guestCursor
        self.cursorShapes = cursorShapes
        self.macPointer = macPointer
        self.dropFiles = dropFiles
        self.dragOut = dragOut
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.black.cgColor
        if dropFiles != nil {
            registerForDraggedTypes([.fileURL])
        }
        // Moves and cursor updates reach a display window that isn't key, as the guest is one desktop across the
        // machine's windows.
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInActiveApp, .inVisibleRect],
                owner: self))
        if index > 0 {
            display.watchPointerAccess { [weak self] access in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.follow(access) } }
            }
        }
    }

    private func follow(_ access: DisplayPointerAccess) {
        guard access != self.access else { return }
        self.access = access
        followLook()
        hooks.pointerAccessChanged?(access)
    }

    var takesPointer: Bool {
        access == .takes
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        hooks.takesFirstClick?() ?? false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        occlusion.map(NotificationCenter.default.removeObserver)
        occlusion = nil
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else {
            endPinch()
            _ = holdPointer(false)
            stopWaking()
            cursorWatch.map { cursorShapes?.stopWatching($0) }
            cursorWatch = nil
            link?.invalidate()
            link = nil
            schedule.isVisible = false
            pacing.forget()
            apply()
            return
        }
        if cursorWatch == nil {
            cursorWatch = cursorShapes?.watch { [weak self] shape in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.follow(shape) } }
            }
        }
        let link = displayLink(target: self, selector: #selector(step(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
        startWaking()
        occlusion = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.followVisibility() }
        }
        observeGeometry(of: window)
        followScreen()
        followVisibility()
    }

    // A pinch ends when the window resigns key; the held pointer goes back to the image's centre whenever the image
    // moves on screen.
    private func observeGeometry(of window: NSWindow) {
        let center = NotificationCenter.default
        windowObservers = [
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.endPinch() }
            }
        ]
        // Another app's pointer is the arrow: the frames draw the guest's cursor in meanwhile.
        for name in [NSApplication.didResignActiveNotification, NSApplication.didBecomeActiveNotification] {
            windowObservers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.followPointerPlace() }
                })
        }
        let moves: [(Notification.Name, AnyObject?)] = [
            (NSWindow.didMoveNotification, window), (NSWindow.didResizeNotification, window),
            (NSWindow.didChangeScreenNotification, window), (NSWindow.didChangeBackingPropertiesNotification, window),
            (NSWindow.didEnterFullScreenNotification, window), (NSWindow.didExitFullScreenNotification, window),
            (NSApplication.didChangeScreenParametersNotification, nil),
        ]
        for (name, object) in moves {
            windowObservers.append(
                center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.recentrePointer() }
                })
        }
        let screens: [(Notification.Name, AnyObject?)] = [
            (NSWindow.didChangeScreenNotification, window), (NSApplication.didChangeScreenParametersNotification, nil),
        ]
        for (name, object) in screens {
            windowObservers.append(
                center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.followScreen() }
                })
        }
    }

    private func startWaking() {
        let wake: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.woke() } }
        }
        #if DEBUG
            guard !isCompanion else {
                if companionToken == nil {
                    companionToken = display.addCompanion(wake)
                }
                return
            }
        #endif
        display.onChange(wake)
    }

    private func stopWaking() {
        #if DEBUG
            guard !isCompanion else {
                companionToken.map(display.removeCompanion)
                companionToken = nil
                return
            }
        #endif
        display.onChange(nil)
    }

    private func followScreen() {
        pacing.follow(screenRate: window?.screen?.maximumFramesPerSecond)
        let range = pacing.range
        if range != loggedRange {
            loggedRange = range
            Self.drawing.notice("Drawing at up to \(range.preferred) frames a second on a \(range.maximum) Hz screen")
        }
        apply()
    }

    private func followVisibility() {
        followPointerPlace()
        schedule.isVisible = window?.occlusionState.contains(.visible) == true
        if schedule.isVisible {
            refresh()
        }
        apply()
    }

    private func woke() {
        schedule.isWoken = true
        apply()
    }

    @objc private func step(_ link: CADisplayLink) {
        #if DEBUG
            target = .seconds(max(0, link.targetTimestamp - CACurrentMediaTime()))
            defer { target = .zero }
        #endif
        refresh()
        apply()
    }

    // Draws the newest frame once it is another, and takes the wake it answers. The link runs on while a scanout's
    // present waits or is on its way.
    func refresh() {
        #if DEBUG
            let isWoken = isCompanion ? companionToken.map(display.takeWake(of:)) ?? false : display.takeWake()
        #else
            let isWoken = display.takeWake()
        #endif
        followFramebuffer()
        let frame = display.frame
        let presenting = presentScanout()
        pacing.saw(newFrame: isWoken || frame != shownFrame || presenting == true)
        schedule.isWoken = pacing.isDrawing
        guard presenting == nil else {
            shownFrame = frame
            return
        }
        guard frame != shownFrame || layer?.contents == nil else { return }
        show(frame)
    }

    private func show(_ frame: FrameID) {
        #if DEBUG
            let started = ContinuousClock.now
            let image = display.image(of: frame, cursor: look.drawsCursorIn || isCompanion)
            let made = ContinuousClock.now
            var keying: Duration?
            if cut == .keyed, let image {
                let keyer = keyer ?? KeyColour()
                self.keyer = keyer
                layer?.contents = keyer.key(image)
                keying = made.duration(to: .now)
            } else {
                layer?.contents = image
            }
            shownFrame = frame
            guard let onShown, let image else { return }
            onShown(
                ShownFrame(
                    image: image, shownAt: .now + target, imageTime: started.duration(to: made),
                    keyingTime: keying, isVisible: window?.occlusionState.contains(.visible) == true))
        #else
            layer?.contents = display.image(cursor: look.drawsCursorIn)
            shownFrame = frame
        #endif
    }

    // Nil while the window draws an image; else whether the presenter has a frame still to present. The layer keeps
    // the last frame while the driver replaces the scanout.
    private func presentScanout() -> Bool? {
        #if DEBUG
            // A companion cuts the frame's image, which an accelerated scanout's layer has not.
            guard !isCompanion else { return nil }
        #endif
        guard case .scanout(let source, let isLive) = display.windowSource else {
            if let scanout, !scanout.view.isHidden {
                scanout.view.isHidden = true
                layer?.contents = nil
            }
            return nil
        }
        let view = scanoutView(of: source)
        if view.isHidden || layer?.contents != nil {
            view.isHidden = false
            layer?.contents = nil
        }
        guard isLive else { return false }
        view.presenter.tick()
        return view.presenter.isPresenting
    }

    private func scanoutView(of source: any ScanoutSource) -> ScanoutView {
        if let scanout, scanout.source == ObjectIdentifier(source) {
            return scanout.view
        }
        scanout?.view.removeFromSuperview()
        let view = ScanoutView(source: source, refreshesItself: false)
        view.presenter.drawsCursor = look.drawsCursorIn
        addSubview(view)
        scanout = (view, ObjectIdentifier(source))
        placeScanout()
        return view
    }

    // Where the image would be, letterboxed at the display's size.
    private func placeScanout() {
        guard let scanout else { return }
        let size = shownFramebuffer ?? display.shownFramebuffer
        scanout.view.frame = size.flatMap { Self.frame(of: $0.width, $0.height, in: bounds) } ?? bounds
    }

    // The scanout's drawable changed size, which the presenter draws at the next step.
    private func wakeScanout() {
        guard let scanout, !scanout.view.isHidden else { return }
        pacing.saw(newFrame: true)
        schedule.isWoken = pacing.isDrawing
        apply()
    }

    private func apply() {
        switch schedule.link {
        case .paused:
            link?.isPaused = true
        case .everyFrame:
            let range = pacing.range
            link?.preferredFrameRateRange = CAFrameRateRange(
                minimum: Float(range.minimum), maximum: Float(range.maximum), preferred: Float(range.preferred))
            link?.isPaused = false
        case .steady(let rate):
            let rate = Float(rate)
            link?.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
            link?.isPaused = false
        }
        guard let interval = schedule.ramfbSampling else {
            sampler?.invalidate()
            sampler = nil
            return
        }
        guard sampler == nil else { return }
        sampler = Timer.scheduledTimer(withTimeInterval: Self.seconds(interval), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.followFramebuffer()
                self.apply()
            }
        }
    }

    // Which framebuffer shows, and its size, for the pointer's pixels and the hidden cursor.
    func followFramebuffer() {
        guard let shown = display.shownFramebuffer else { return }
        schedule.showsGPU = shown.isGPU
        guard shownFramebuffer.map({ $0 != shown }) ?? true else { return }
        shownFramebuffer = shown
        #if DEBUG
            applyCut()
        #endif
        placeScanout()
        followPointerPlace()
        recentrePointer()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeScanout()
        wakeScanout()
        followPointerPlace()
        recentrePointer()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        wakeScanout()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        recentrePointer()
    }

    // How the view maps its points to the display's pixels.
    private var mapping: DisplayMapping? {
        guard let size = display.size else { return nil }
        #if DEBUG
            if case .crop(let rect) = cut {
                return .crop(rect)
            }
        #endif
        return .whole(width: size.width, height: size.height)
    }

    #if DEBUG
        // MARK: - A companion's cut (ADR-0202)

        private func applyCut() {
            guard let layer else { return }
            switch cut {
            case .whole:
                layer.contentsGravity = .resizeAspect
                layer.backgroundColor = NSColor.black.cgColor
            case .crop:
                layer.contentsGravity = .resize
                layer.backgroundColor = NSColor.black.cgColor
            case .keyed:
                layer.contentsGravity = .resize
                layer.backgroundColor = nil
            }
            let size = display.size ?? (0, 0)
            layer.contentsRect =
                mapping?.contentsRect(width: size.width, height: size.height)
                ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            followPointerPlace()
        }

        func companion(_ cut: DisplayCut) -> any DisplayCompanionView {
            let view = FramebufferView(
                display: display, index: index, input: input, wheelResolution: wheelResolution,
                guestCursor: guestCursor, macPointer: macPointer)
            view.isCompanion = true
            view.cut = cut
            return view
        }

        var displaySize: (width: Int, height: Int)? {
            display.size
        }

        func point(of pixel: DisplayPoint) -> CGPoint? {
            mapping?.point(of: pixel, in: bounds)
        }

        func pixel(at point: CGPoint) -> DisplayPoint? {
            mapping?.pixel(at: point, in: bounds)
        }
    #endif

    // MARK: - The person's keys

    // Keys reach the guest only through the window's router, which lets go of what it pressed when capture ends: a key
    // AppKit hands the view past it, as one whose event names no window, would stay down in the guest (ADR-0054).
    override func keyDown(with event: NSEvent) {}

    override func keyUp(with event: NSEvent) {}

    override func flagsChanged(with event: NSEvent) {}

    // MARK: - The person's pointer

    var showsMacPointer = false {
        didSet {
            guard showsMacPointer != oldValue else { return }
            followLook()
        }
    }

    // MARK: - The guest's cursor on the Mac's pointer (ADR-0226)

    private func follow(_ shape: GuestCursorShape?) {
        guard shape != self.shape else { return }
        self.shape = shape
        followPointerPlace()
    }

    // Where the Mac's pointer is from an event's location, or else from the screens: a window AppKit moved to
    // another Space or covered sends no exit.
    private func followPointerPlace(at location: NSPoint? = nil) {
        let place = pointerPlace(at: location)
        let moved = place != pointerPlace
        pointerPlace = place
        followLook(settingCursor: moved || location == nil)
    }

    private func pointerPlace(at location: NSPoint?) -> PointerPlace {
        guard NSApp.isActive, let window, window.isVisible, window.occlusionState.contains(.visible) else {
            return .elsewhere
        }
        let point: NSPoint
        if let location {
            point = location
        } else {
            let screen = NSEvent.mouseLocation
            guard NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0) == window.windowNumber else {
                return .elsewhere
            }
            point = convert(window.convertPoint(fromScreen: screen), from: nil)
        }
        guard visibleRect.contains(point) else { return .elsewhere }
        return mapping?.frame(in: bounds)?.contains(point) == true ? .picture : .bars
    }

    private func followLook(settingCursor: Bool = false) {
        let look = GuestCursor.look(
            shape: shape, takesPointer: takesPointer, agentDrives: showsMacPointer, holdsPointer: holdsPointer,
            pointerInside: pointerPlace == .picture)
        let changed = look != self.look
        let redraws = look.drawsCursorIn != self.look.drawsCursorIn
        self.look = look
        if settingCursor || changed {
            setCursor()
        }
        guard redraws else { return }
        scanout?.view.presenter.drawsCursor = look.drawsCursorIn
        wakeScanout()
        if scanout.map({ $0.view.isHidden }) ?? true, layer?.contents != nil {
            show(display.frame)
        }
    }

    // The Mac's cursor over the picture, and the arrow over the bars beside it; elsewhere another view's.
    private func setCursor() {
        switch (pointerPlace, look.pointer) {
        case (.elsewhere, _):
            return
        case (.bars, _), (.picture, .arrow):
            NSCursor.arrow.set()
        case (.picture, .hidden):
            Self.hidden.set()
        case (.picture, .guest(let shape)):
            let ratio = pixelsPerPoint
            let cursor: NSCursor
            if let made = madeCursor, made.serial == shape.serial, made.pixelsPerPoint == ratio {
                cursor = made.cursor
            } else {
                cursor = GuestCursor.cursor(of: shape, pixelsPerPoint: ratio)
                madeCursor = (shape.serial, ratio, cursor)
            }
            cursor.set()
            hooks.cursorSet?(cursor, shape)
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        pointerPlace = pointerPlace(at: convert(event.locationInWindow, from: nil))
        followLook(settingCursor: true)
    }

    override func mouseEntered(with event: NSEvent) {
        followPointerPlace(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        pointerPlace = .elsewhere
        followLook()
    }

    private static let hidden = NSCursor(
        image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)

    override func mouseMoved(with event: NSEvent) {
        guard !holdsPointer else { return heldMove(event) }
        followPointerPlace(at: convert(event.locationInWindow, from: nil))
        guard let point = pixel(of: event) else { return }
        guard takesPointer else { return refused() }
        input(.action(.move(to: point)))
    }

    private func refused() {
        hooks.pointerRefused?(access)
    }

    override func mouseDown(with event: NSEvent) {
        press(.left, event)
    }

    override func rightMouseDown(with event: NSEvent) {
        press(.right, event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if let button = Self.button(event.buttonNumber) {
            press(button, event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        release(.left, event)
    }

    override func rightMouseUp(with event: NSEvent) {
        release(.right, event)
    }

    override func otherMouseUp(with event: NSEvent) {
        if let button = Self.button(event.buttonNumber) {
            release(button, event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        drag(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        drag(event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        drag(event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard takesPointer || holdsPointer else { return refused() }
        scroll(
            deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY, isPrecise: event.hasPreciseScrollingDeltas,
            phase: event.phase, at: pixel(of: event))
    }

    // A trackpad's momentum goes too, so the Mac's inertia reaches the guest as more wheel events.
    func scroll(deltaX: Double, deltaY: Double, isPrecise: Bool, phase: NSEvent.Phase, at point: DisplayPoint?) {
        let notches = scrolled.add(
            deltaX: deltaX, deltaY: deltaY, isPrecise: isPrecise, beginsGesture: Self.begins(phase),
            pixelsPerPoint: pixelsPerPoint, scale: display.scale, resolution: wheelResolution(holdsPointer))
        guard notches.x != 0 || notches.y != 0 else { return }
        if holdsPointer {
            input(.pointer(.mouse(MouseReport(buttons: heldButtons, wheelX: notches.x, wheelY: notches.y))))
            return
        }
        guard let point else { return }
        input(.action(.scroll(at: point, deltaX: notches.x, deltaY: notches.y, modifiers: [])))
    }

    override func magnify(with event: NSEvent) {
        guard takesPointer else { return refused() }
        pinch(magnification: event.magnification, phase: event.phase, at: nearestPixel(of: event))
    }

    // A pinch is Control and the vertical wheel at its first point; rotation and smart zoom go nowhere.
    func pinch(magnification: Double, phase: NSEvent.Phase, at point: DisplayPoint?) {
        guard !holdsPointer else { return }
        let notches = scrolled.zoom(
            magnification: magnification, beginsGesture: Self.begins(phase), resolution: wheelResolution(false))
        let ends = phase.contains(.ended) || phase.contains(.cancelled)
        if notches != 0, let point = pinching ?? point {
            pinching = ends ? nil : point
            input(.pointer(.zoom(at: point, notches: notches, ends: ends)))
        } else if ends {
            endPinch()
        }
    }

    private func endPinch() {
        guard let point = pinching else { return }
        pinching = nil
        input(.pointer(.zoom(at: point, notches: 0, ends: true)))
    }

    private static func begins(_ phase: NSEvent.Phase) -> Bool {
        phase.contains(.began) || phase.contains(.mayBegin)
    }

    private func press(_ button: MouseButton, _ event: NSEvent) {
        guard !holdsPointer else {
            heldButtons.insert(button)
            input(.pointer(.mouse(MouseReport(buttons: heldButtons))))
            return
        }
        guard let point = pixel(of: event) else { return }
        guard takesPointer else { return refused() }
        pressed.insert(button)
        input(.action(.buttonDown(button, at: point)))
    }

    // Wherever it comes up, at the display's edge off the frame.
    private func release(_ button: MouseButton, _ event: NSEvent) {
        if button == .left {
            leaving = .inside
        }
        if heldButtons.remove(button) != nil {
            input(.pointer(.mouse(MouseReport(buttons: heldButtons))))
            return
        }
        guard pressed.remove(button) != nil, let point = dragPixel(of: event) else { return }
        input(.action(.buttonUp(button, at: point)))
    }

    // Off the view, a drag of the left button asks the guest once for its files.
    private func drag(_ event: NSEvent) {
        guard !holdsPointer else { return heldMove(event) }
        guard !pressed.isEmpty, let point = dragPixel(of: event) else { return }
        input(.action(.move(to: point)))
        lastDrag = event
        guard pressed.contains(.left), leaving == .inside, dragOut != nil, point.display == index,
            !bounds.contains(convert(event.locationInWindow, from: nil))
        else { return }
        leaving = .asking
        asked += 1
        let ask = asked
        Task { await takeDrag(at: point, ask: ask) }
    }

    private func pixel(of event: NSEvent) -> DisplayPoint? {
        mapping?.pixel(at: convert(event.locationInWindow, from: nil), in: bounds)?.on(index)
    }

    private func nearestPixel(of event: NSEvent) -> DisplayPoint? {
        mapping?.nearestPixel(at: convert(event.locationInWindow, from: nil), in: bounds)?.on(index)
    }

    // AppKit sends a drag to the view where its button went down: off the frame, over another of the machine's display
    // windows it goes on there, and over none it stays at this display's edge (ADR-0226).
    private func dragPixel(of event: NSEvent) -> DisplayPoint? {
        if pixel(of: event) == nil, let window, let siblingPoint = hooks.siblingPoint,
            let point = siblingPoint(window.convertPoint(toScreen: event.locationInWindow))
        {
            return point
        }
        return nearestPixel(of: event)
    }

    // Guest pixels per point of the view, as the image is shown.
    private var pixelsPerPoint: Double {
        mapping?.pixelsPerPoint(in: bounds) ?? 1
    }

    // NSEvent's numbers: 2 is the middle button, 3 and 4 the side ones.
    private static func button(_ number: Int) -> MouseButton? {
        switch number {
        case 2: .middle
        case 3: .back
        case 4: .forward
        default: nil
        }
    }

    // MARK: - Capture Pointer (ADR-0113)

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "input")
    private static let drawing = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    func holdPointer(_ holds: Bool) -> Bool {
        guard holds != holdsPointer else { return true }
        #if DEBUG
            guard !isCompanion else { return false }
        #endif
        guard holds else {
            releasePointer()
            return true
        }
        guard window != nil, let centre = imageCentre() else { return false }
        endPinch()
        heldFrom = macPointer.location()
        heldMotion = (0, 0)
        (warpedTo, warpedBy) = (heldFrom, (0, 0))
        holdsPointer = true
        followLook()
        warp(to: centre)
        macPointer.associate(false)
        macPointer.hide()
        return true
    }

    // The Mac's pointer comes back where the guest's cursor is, when the guest shows one, else where it was.
    private func releasePointer() {
        holdsPointer = false
        if !heldButtons.isEmpty {
            heldButtons = []
            input(.pointer(.mouse(MouseReport())))
        }
        // Associating after the warp keeps macOS from holding the pointer still for a moment after it.
        if let back = guestCursor().flatMap(quartzPoint(of:)) ?? heldFrom ?? imageCentre() {
            macPointer.warp(back)
        }
        macPointer.associate(true)
        macPointer.unhide()
        (heldFrom, warpedTo, warpedBy) = (nil, nil, (0, 0))
        followPointerPlace()
    }

    func recentrePointer() {
        guard holdsPointer, let centre = imageCentre() else { return }
        warp(to: centre)
    }

    private func warp(to point: CGPoint) {
        if let from = warpedTo {
            warpedBy.x += point.x - from.x
            warpedBy.y += point.y - from.y
        }
        warpedTo = point
        macPointer.warp(point)
    }

    // AppKit's deltas are points, positive right and down, as the mouse's motion, with the view's warps in them.
    private func heldMove(_ event: NSEvent) {
        Self.logger.debug("held move \(event.deltaX, privacy: .public) \(event.deltaY, privacy: .public)")
        let ratio = pixelsPerPoint
        heldMotion.x += (Double(event.deltaX) - warpedBy.x) * ratio
        heldMotion.y += (Double(event.deltaY) - warpedBy.y) * ratio
        warpedBy = (0, 0)
        let (x, y) = (heldMotion.x.rounded(.towardZero), heldMotion.y.rounded(.towardZero))
        heldMotion.x -= x
        heldMotion.y -= y
        guard x != 0 || y != 0 else { return }
        input(.pointer(.mouse(MouseReport(deltaX: Int(x), deltaY: Int(y), buttons: heldButtons))))
    }

    private func imageCentre() -> CGPoint? {
        guard let frame = mapping?.frame(in: bounds) else { return nil }
        return quartzPoint(CGPoint(x: frame.midX, y: frame.midY))
    }

    // The middle of the guest's pixel on screen.
    private func quartzPoint(of pixel: DisplayPoint) -> CGPoint? {
        mapping?.point(of: pixel, in: bounds).flatMap { quartzPoint($0) }
    }

    // A point of the view in the global display space.
    private func quartzPoint(_ point: CGPoint) -> CGPoint? {
        guard let window, let height = macPointer.primaryScreenHeight() else { return nil }
        let screen = window.convertPoint(toScreen: convert(point, to: nil))
        return CGPoint(x: screen.x, y: height - screen.y)
    }

    // MARK: - Files dragged off the view

    // The guest's drag ended at the edge, and the person's goes on over the Mac from the last place it moved to.
    private func takeDrag(at point: DisplayPoint, ask: Int) async {
        guard let dragOut else { return }
        // Windows' helper moves the pointer itself.
        let files = await dragOut.take(point) {}
        guard leaving == .asking, ask == asked else { return }
        guard !files.isEmpty, pressed.contains(.left), let event = lastDrag else {
            leaving = .declined
            return
        }
        pressed.remove(.left)
        input(.action(.buttonUp(.left, at: point)))
        leaving = .dragging
        let location = convert(event.locationInWindow, from: nil)
        let items = files.enumerated().map { index, file in draggingItem(file, at: location, index: index) }
        beginDraggingSession(with: items, event: event, source: self)
    }

    private func draggingItem(_ file: DraggedFile, at location: NSPoint, index: Int) -> NSDraggingItem {
        let writer: any NSPasteboardWriting
        let icon: NSImage
        switch file.source {
        case .mac(let path):
            writer = URL(filePath: path) as NSURL
            icon = NSWorkspace.shared.icon(forFile: path)
        case .guest:
            let type =
                file.isFolder
                ? UTType.folder : UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            provider.userInfo = file
            writer = provider
            icon = NSWorkspace.shared.icon(for: type)
        }
        let item = NSDraggingItem(pasteboardWriter: writer)
        let side = 64.0
        let offset = Double(min(index, 4)) * 6
        item.setDraggingFrame(
            NSRect(x: location.x - side / 2 + offset, y: location.y - side / 2 - offset, width: side, height: side),
            contents: icon)
        return item
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        leaving = .inside
    }

    // The SDK marks these main actor, but AppKit asks for the queue on a queue of File Coordination's when another
    // app takes the file; neither needs the view's state.
    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String
    {
        (provider.userInfo as? DraggedFile)?.name ?? ""
    }

    nonisolated func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue {
        promises
    }

    nonisolated func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL,
        completionHandler: @escaping @Sendable ((any Error)?) -> Void
    ) {
        guard let copy = dragOut?.copy, let file = provider.userInfo as? DraggedFile,
            case .guest(let guest) = file.source
        else {
            completionHandler(CocoaError(.fileWriteUnknown))
            return
        }
        Task {
            do {
                try await copy(guest, url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }

    // MARK: - Dropped files

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !holdsPointer, guestPoint(of: sender) != nil, !files(of: sender).isEmpty else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let files = files(of: sender)
        guard !holdsPointer, let dropFiles, let point = guestPoint(of: sender), !files.isEmpty else { return false }
        dropFiles(files, point)
        return true
    }

    private func files(of drag: any NSDraggingInfo) -> [URL] {
        let objects = drag.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    private func guestPoint(of drag: any NSDraggingInfo) -> DisplayPoint? {
        mapping?.pixel(at: convert(drag.draggingLocation, from: nil), in: bounds)?.on(index)
    }

    // The pixel of a display of `width` by `height` at a point of the view, whose frame shows it letterboxed and
    // whose y grows upwards; nil on the bars.
    nonisolated static func pixel(at location: CGPoint, in bounds: CGRect, width: Int, height: Int) -> DisplayPoint? {
        guard let (x, y) = position(of: location, in: bounds, width: width, height: height),
            (0..<width).contains(x), (0..<height).contains(y)
        else { return nil }
        return DisplayPoint(x: x, y: y)
    }

    // The same, or the nearest pixel at the display's edge for a point on the bars or off the view.
    nonisolated static func nearestPixel(at location: CGPoint, in bounds: CGRect, width: Int, height: Int)
        -> DisplayPoint?
    {
        guard let (x, y) = position(of: location, in: bounds, width: width, height: height) else { return nil }
        return DisplayPoint(x: min(max(x, 0), width - 1), y: min(max(y, 0), height - 1))
    }

    // Where the frame shows a display of `width` by `height` in the view.
    nonisolated static func frame(of width: Int, _ height: Int, in bounds: CGRect) -> CGRect? {
        guard width > 0, height > 0 else { return nil }
        let scale = min(bounds.width / CGFloat(width), bounds.height / CGFloat(height))
        guard scale > 0 else { return nil }
        let size = CGSize(width: CGFloat(width) * scale, height: CGFloat(height) * scale)
        return CGRect(
            origin: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), size: size)
    }

    private nonisolated static func position(of location: CGPoint, in bounds: CGRect, width: Int, height: Int)
        -> (x: Int, y: Int)?
    {
        guard let frame = frame(of: width, height, in: bounds) else { return nil }
        let scale = frame.width / CGFloat(width)
        return (
            Int(((location.x - frame.minX) / scale).rounded(.down)),
            Int((CGFloat(height) - (location.y - frame.minY) / scale).rounded(.down))
        )
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return max(0, Double(seconds) + Double(attoseconds) / 1e18)
    }
}

#if DEBUG
    extension FramebufferView: DisplayCompanionView {}
#endif
