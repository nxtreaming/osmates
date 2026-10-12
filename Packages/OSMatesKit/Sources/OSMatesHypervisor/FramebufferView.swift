import AppKit
import OSMatesDomain
import UniformTypeIdentifiers

// Shows a machine's display, drawing a new image only when the frame count moves, and not at all while the window
// cannot be seen. It sizes its window as `DisplayWindowSizing` decides, and letterboxes the frame meanwhile. While its
// window is key, the person's pointer moves the guest's over the frame, where the guest draws it (ADR-0043). With a
// drop handler it takes files dragged from the Mac onto the frame; with a drag out, a drag of files in the guest that
// leaves the view goes on as a drag of the Mac's.
@MainActor
final class FramebufferView: NSView, NSDraggingSource, NSFilePromiseProviderDelegate {
    private let display: MachineDisplay
    private var sizing: DisplayWindowSizing
    private let requestDisplay: @Sendable (_ width: Int, _ height: Int) -> Void
    private let input: @Sendable (InputAction) -> Void
    private let dropFiles: HypervisorEngine.DropHandler?
    nonisolated private let dragOut: HypervisorEngine.DragOut?
    private var timer: Timer?
    private var settleTimer: Timer?
    private var shownFrame: UInt64?
    private var shownFramebuffer: (width: Int, height: Int, isGPU: Bool)?
    private var occlusion: (any NSObjectProtocol)?
    // The person's buttons down in the guest, the wheel's part of a notch, and the drag off the view.
    private var pressed: Set<MouseButton> = []
    private var scrolled = ScrollNotches()
    private var leaving = Leaving.inside
    private var lastDrag: NSEvent?
    // Each drag off the view asks anew; an answer to one before is let go.
    private var asked = 0
    nonisolated private let promises = OperationQueue()

    private enum Leaving {
        case inside, asking, declined, dragging
    }

    init(
        display: MachineDisplay, sizing: DisplayWindowSizing, input: @escaping @Sendable (InputAction) -> Void,
        dropFiles: HypervisorEngine.DropHandler? = nil, dragOut: HypervisorEngine.DragOut? = nil,
        requestDisplay: @escaping @Sendable (_ width: Int, _ height: Int) -> Void
    ) {
        self.display = display
        self.sizing = sizing
        self.input = input
        self.dropFiles = dropFiles
        self.dragOut = dragOut
        self.requestDisplay = requestDisplay
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.black.cgColor
        if dropFiles != nil {
            registerForDraggedTypes([.fileURL])
        }
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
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
        if !sizing.isOpen {
            perform(sizing.opened(content: contentSize(of: window), screen: screenSize(for: window)))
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
        window?.invalidateCursorRects(for: self)
        guard let window,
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
        window.invalidateCursorRects(for: self)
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

    // MARK: - The person's pointer

    // The Mac's pointer hides over the frame, where the guest draws its own.
    override func resetCursorRects() {
        guard let size = display.size, let frame = Self.frame(of: size.width, size.height, in: bounds) else { return }
        addCursorRect(frame, cursor: Self.hidden)
    }

    private static let hidden = NSCursor(
        image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)

    override func mouseMoved(with event: NSEvent) {
        guard let point = pixel(of: event) else { return }
        input(.move(to: point))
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
        let notches = scrolled.add(
            deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
            isPrecise: event.hasPreciseScrollingDeltas)
        guard notches.x != 0 || notches.y != 0, let point = pixel(of: event) else { return }
        input(.scroll(at: point, deltaX: Double(notches.x), deltaY: Double(notches.y), modifiers: []))
    }

    private func press(_ button: MouseButton, _ event: NSEvent) {
        guard let point = pixel(of: event) else { return }
        pressed.insert(button)
        input(.buttonDown(button, at: point))
    }

    // Wherever it comes up, at the display's edge off the frame.
    private func release(_ button: MouseButton, _ event: NSEvent) {
        if button == .left {
            leaving = .inside
        }
        guard pressed.remove(button) != nil, let point = nearestPixel(of: event) else { return }
        input(.buttonUp(button, at: point))
    }

    // Off the view, a drag of the left button asks the guest once for its files.
    private func drag(_ event: NSEvent) {
        guard !pressed.isEmpty, let point = nearestPixel(of: event) else { return }
        input(.move(to: point))
        lastDrag = event
        guard pressed.contains(.left), leaving == .inside, dragOut != nil,
            !bounds.contains(convert(event.locationInWindow, from: nil))
        else { return }
        leaving = .asking
        asked += 1
        let ask = asked
        Task { await takeDrag(at: point, ask: ask) }
    }

    private func pixel(of event: NSEvent) -> DisplayPoint? {
        guard let size = display.size else { return nil }
        return Self.pixel(
            at: convert(event.locationInWindow, from: nil), in: bounds, width: size.width, height: size.height)
    }

    private func nearestPixel(of event: NSEvent) -> DisplayPoint? {
        guard let size = display.size else { return nil }
        return Self.nearestPixel(
            at: convert(event.locationInWindow, from: nil), in: bounds, width: size.width, height: size.height)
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

    // MARK: - Files dragged off the view

    // The guest's drag ended at the edge, and the person's goes on over the Mac from the last place it moved to.
    private func takeDrag(at point: DisplayPoint, ask: Int) async {
        guard let dragOut else { return }
        let files = await dragOut.take(point)
        guard leaving == .asking, ask == asked else { return }
        guard !files.isEmpty, pressed.contains(.left), let event = lastDrag else {
            leaving = .declined
            return
        }
        pressed.remove(.left)
        input(.buttonUp(.left, at: point))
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
        guard guestPoint(of: sender) != nil, !files(of: sender).isEmpty else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let files = files(of: sender)
        guard let dropFiles, let point = guestPoint(of: sender), !files.isEmpty else { return false }
        dropFiles(files, point)
        return true
    }

    private func files(of drag: any NSDraggingInfo) -> [URL] {
        let objects = drag.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    private func guestPoint(of drag: any NSDraggingInfo) -> DisplayPoint? {
        guard let size = display.size else { return nil }
        return Self.pixel(
            at: convert(drag.draggingLocation, from: nil), in: bounds, width: size.width, height: size.height)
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

// The wheel's whole notches from the Mac's scrolling: a mouse wheel's line is a notch, and a trackpad's points make
// one every `pointsPerNotch`. AppKit's deltas move the content, so the wheel turns the other way.
struct ScrollNotches {
    static let pointsPerNotch = 40.0
    private var x = 0.0
    private var y = 0.0

    mutating func add(deltaX: Double, deltaY: Double, isPrecise: Bool) -> (x: Int, y: Int) {
        let scale = isPrecise ? 1 / Self.pointsPerNotch : 1
        x -= deltaX * scale
        y -= deltaY * scale
        let notches = (x: Int(x.rounded(.towardZero)), y: Int(y.rounded(.towardZero)))
        x -= Double(notches.x)
        y -= Double(notches.y)
        return notches
    }
}
