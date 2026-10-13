import AppKit
import OSMatesDomain
import QuartzCore
import UniformTypeIdentifiers

// Draws only when something new waits, and not at all while nobody sees it (FX-07, ADR-0048).
@MainActor
final class FramebufferView: NSView, NSDraggingSource, NSFilePromiseProviderDelegate {
    private let display: MachineDisplay
    let input: @Sendable (InputAction) -> Void
    private let dropFiles: HypervisorEngine.DropHandler?
    nonisolated private let dragOut: HypervisorEngine.DragOut?
    private var link: CADisplayLink?
    private var sampler: Timer?
    private var schedule = RedrawSchedule()
    private var shownFrame: UInt64?
    private var shownFramebuffer: (width: Int, height: Int, isGPU: Bool)?
    private var occlusion: (any NSObjectProtocol)?
    // The modifier keys down in the guest, which tell a flags change's press from its release.
    private var heldModifiers: Set<Key> = []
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
        display: MachineDisplay, input: @escaping @Sendable (InputAction) -> Void,
        dropFiles: HypervisorEngine.DropHandler? = nil, dragOut: HypervisorEngine.DragOut? = nil
    ) {
        self.display = display
        self.input = input
        self.dropFiles = dropFiles
        self.dragOut = dragOut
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

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        occlusion.map(NotificationCenter.default.removeObserver)
        occlusion = nil
        guard let window else {
            display.onChange(nil)
            link?.invalidate()
            link = nil
            schedule.isVisible = false
            apply()
            return
        }
        let link = displayLink(target: self, selector: #selector(step(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
        display.onChange { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.woke() } }
        }
        occlusion = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.followVisibility() }
        }
        followVisibility()
    }

    private func followVisibility() {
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
        refresh()
        apply()
    }

    // Draws the newest frame once its count moved, and takes the wake it answers.
    private func refresh() {
        schedule.isWoken = display.takeWake()
        followFramebuffer()
        let frame = display.frame
        guard frame != shownFrame || layer?.contents == nil else { return }
        layer?.contents = display.image()
        shownFrame = frame
    }

    private func apply() {
        switch schedule.link {
        case .paused:
            link?.isPaused = true
        case .everyFrame:
            link?.preferredFrameRateRange = .default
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
    private func followFramebuffer() {
        guard let shown = display.shownFramebuffer else { return }
        schedule.showsGPU = shown.isGPU
        guard shownFramebuffer.map({ $0 != shown }) ?? true else { return }
        shownFramebuffer = shown
        window?.invalidateCursorRects(for: self)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }

    // MARK: - The person's keys

    // A held key gives the guest one press, which it repeats itself; Caps Lock changes its light with each press.
    override func keyDown(with event: NSEvent) {
        guard !event.isARepeat, let key = MacKeyCodes.key(for: event.keyCode) else { return }
        input(.keyDown(key))
    }

    override func keyUp(with event: NSEvent) {
        guard let key = MacKeyCodes.key(for: event.keyCode) else { return }
        input(.keyUp(key))
    }

    override func flagsChanged(with event: NSEvent) {
        guard let key = MacKeyCodes.key(for: event.keyCode) else { return }
        if key == .capsLock {
            input(.press(Keystroke(.capsLock)))
            return
        }
        guard let modifier = key.modifier else { return }
        if event.modifierFlags.contains(Self.flag(modifier)), !heldModifiers.contains(key) {
            heldModifiers.insert(key)
            input(.keyDown(key))
        } else if heldModifiers.remove(key) != nil {
            input(.keyUp(key))
        }
    }

    private static func flag(_ modifier: KeyModifier) -> NSEvent.ModifierFlags {
        switch modifier {
        case .shift: .shift
        case .control: .control
        case .option: .option
        case .command: .command
        }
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
