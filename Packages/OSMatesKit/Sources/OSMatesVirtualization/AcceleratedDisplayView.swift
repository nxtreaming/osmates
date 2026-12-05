import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout

// The view that takes the person's pointer and the focus, and over it one of the GPU's scanouts, a sibling events pass
// through. The scanout leaves the guest's cursor out while the Mac's pointer wears it (ADR-0226).
final class AcceleratedDisplayView: NSView {
    let scanout: ScanoutView
    let input: AcceleratedInputView

    init(_ inputView: AcceleratedInputView, source: any ScanoutSource) {
        scanout = ScanoutView(source: source)
        input = inputView
        super.init(frame: .zero)
        for view in [inputView, scanout] {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
        inputView.drawsCursor = { [weak scanout] draws in scanout?.presenter.drawsCursor = draws }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func stop() {
        scanout.stop()
    }
}

// The person's pointer over one of the accelerated GPU's displays, as the window's input to the machine: moves,
// buttons and the wheel at the guest's pixel under the pointer, on the view's display, which the guest agent's tablet
// takes (ADR-0175). The scanout fills the view, so its bounds are the whole display. Keys come from the window's
// capture, never through this view. The guest is one desktop across the machine's windows: moves reach a view whose
// window isn't key, a click from another of the machine's windows reaches the guest, and a drag that leaves the window
// goes on in the sibling under it. The Mac's pointer wears the guest's cursor (ADR-0226).
public final class AcceleratedInputView: NSView {
    // Which of the machine's displays it shows, which its points name.
    public let index: Int
    private let input: @Sendable (WindowInput) -> Void
    // The display's size and scale now, which the machine sets at each change.
    var shown: DisplaySpec? {
        didSet {
            guard shown != oldValue else { return }
            followPointerPlace()
        }
    }
    private var pressed: Set<MouseButton> = []
    // Whether the guest takes the pointer through this display, and why not.
    private(set) var access = DisplayPointerAccess.everyDisplayWaitsForAgent
    // The guest's cursor shape the machine's displays share, and the Mac's cursor made from it at the view's scale.
    private let cursorShapes: GuestCursorShapes?
    private var cursorWatch: Int?
    private var shape: GuestCursorShape?
    private var isPointerInside = false
    private var look = GuestCursor.Look(pointer: .hidden, drawsCursorIn: true)
    private var madeCursor: (serial: UInt64, pixelsPerPoint: Double, cursor: NSCursor)?
    private var observers: [any NSObjectProtocol] = []
    // The scanout over the view draws the guest's cursor in, or leaves it out.
    var drawsCursor: (Bool) -> Void = { _ in }
    // What the worker tells it of the machine's other windows.
    public let hooks = DisplayWindowHooks()

    // While an agent drives the machine the guest's pointer is the agent's, so the Mac's shows over the display
    // (ADR-0085).
    public var showsMacPointer = false {
        didSet {
            guard showsMacPointer != oldValue else { return }
            followLook()
        }
    }

    init(
        index: Int = 0, shown: DisplaySpec?, cursorShapes: GuestCursorShapes? = nil,
        input: @escaping @Sendable (WindowInput) -> Void
    ) {
        self.index = index
        self.shown = shown
        self.cursorShapes = cursorShapes
        self.input = input
        super.init(frame: .zero)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInActiveApp, .inVisibleRect],
                owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    var takesPointer: Bool {
        access == .takes
    }

    // The guest takes the pointer once its agent opened the tablet, and on a display after the first once it also
    // reported the desktop's layout.
    func setPointerAccess(_ access: DisplayPointerAccess) {
        guard access != self.access else { return }
        self.access = access
        followLook()
        hooks.pointerAccessChanged?(access)
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        hooks.takesFirstClick?() ?? false
    }

    // Another app's pointer, or a window macOS hid, is no one's over the display: the frames draw the guest's cursor
    // in meanwhile.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let window else {
            cursorWatch.map { cursorShapes?.stopWatching($0) }
            cursorWatch = nil
            return
        }
        if cursorWatch == nil {
            cursorWatch = cursorShapes?.watch { [weak self] shape in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.follow(shape) } }
            }
        }
        let changes: [(Notification.Name, AnyObject?)] = [
            (NSApplication.didResignActiveNotification, nil), (NSApplication.didBecomeActiveNotification, nil),
            (NSWindow.didChangeOcclusionStateNotification, window),
        ]
        for (name, object) in changes {
            observers.append(
                NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.followPointerPlace() }
                })
        }
        followPointerPlace()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        followPointerPlace()
    }

    public override func keyDown(with event: NSEvent) {}

    public override func keyUp(with event: NSEvent) {}

    public override func flagsChanged(with event: NSEvent) {}

    // MARK: - The guest's cursor on the Mac's pointer

    private func follow(_ shape: GuestCursorShape?) {
        guard shape != self.shape else { return }
        self.shape = shape
        followPointerPlace()
    }

    // Whether the Mac's pointer is over the display, from the screens: a window AppKit moved to another Space or
    // covered sends no exit.
    private func followPointerPlace() {
        isPointerInside = pointerIsInside()
        followLook(settingCursor: true)
    }

    private func pointerIsInside() -> Bool {
        guard NSApp?.isActive == true, let window, window.isVisible, window.occlusionState.contains(.visible) else {
            return false
        }
        let screen = NSEvent.mouseLocation
        guard NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0) == window.windowNumber else {
            return false
        }
        return visibleRect.contains(convert(window.convertPoint(fromScreen: screen), from: nil))
    }

    private func followLook(settingCursor: Bool = false) {
        let look = GuestCursor.look(
            shape: shape, takesPointer: takesPointer, agentDrives: showsMacPointer, holdsPointer: false,
            pointerInside: isPointerInside)
        let changed = look != self.look
        let redraws = look.drawsCursorIn != self.look.drawsCursorIn
        self.look = look
        if settingCursor || changed {
            setCursor()
        }
        if redraws {
            drawsCursor(look.drawsCursorIn)
        }
    }

    // The Mac's cursor over the display; elsewhere another view's.
    private func setCursor() {
        guard isPointerInside else { return }
        switch look.pointer {
        case .arrow:
            NSCursor.arrow.set()
        case .hidden:
            Self.hidden.set()
        case .guest(let shape):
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

    public override func cursorUpdate(with event: NSEvent) {
        isPointerInside = visibleRect.contains(convert(event.locationInWindow, from: nil))
        followLook(settingCursor: true)
    }

    public override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        followLook(settingCursor: true)
    }

    public override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        followLook()
    }

    private static let hidden = NSCursor(
        image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)

    // Guest pixels per point of the view.
    private var pixelsPerPoint: Double {
        guard let shown, bounds.width > 0 else { return 1 }
        return Double(shown.width) / bounds.width
    }

    // MARK: - The person's pointer

    // Display 0's input goes to the machine, which drops it until the agent opened the tablet; a later display's waits
    // here for the layout too.
    private var refusesPointer: Bool {
        index > 0 && !takesPointer
    }

    private func refused() {
        hooks.pointerRefused?(access)
    }

    public override func mouseMoved(with event: NSEvent) {
        if !isPointerInside {
            isPointerInside = true
            followLook(settingCursor: true)
        }
        guard let point = pixel(of: event) else { return }
        guard !refusesPointer else { return refused() }
        input(.action(.move(to: point)))
    }

    public override func mouseDown(with event: NSEvent) {
        press(.left, event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        press(.right, event)
    }

    public override func otherMouseDown(with event: NSEvent) {
        if let button = Self.button(event.buttonNumber) {
            press(button, event)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        release(.left, event)
    }

    public override func rightMouseUp(with event: NSEvent) {
        release(.right, event)
    }

    public override func otherMouseUp(with event: NSEvent) {
        if let button = Self.button(event.buttonNumber) {
            release(button, event)
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        drag(event)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        drag(event)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        drag(event)
    }

    // A mouse wheel's line is a notch; a trackpad's points are guest pixels at the view's ratio, a notch
    // `InputAction.pixelsPerNotch` of them at the guest's scale 1. AppKit's deltas move the content, so the wheel turns
    // the other way. A trackpad's momentum goes too.
    public override func scrollWheel(with event: NSEvent) {
        guard !refusesPointer else { return refused() }
        guard let point = pixel(of: event), let notches = notches(of: event) else { return }
        input(.action(.scroll(at: point, deltaX: notches.x, deltaY: notches.y, modifiers: [])))
    }

    func notches(of event: NSEvent) -> (x: Double, y: Double)? {
        guard let shown, bounds.width > 0 else { return nil }
        let pixelsPerPoint = Double(shown.width) / bounds.width
        let perDelta =
            event.hasPreciseScrollingDeltas
            ? pixelsPerPoint / (InputAction.pixelsPerNotch * Double(max(shown.scale, 1))) : 1
        let notches = (x: -event.scrollingDeltaX * perDelta, y: -event.scrollingDeltaY * perDelta)
        guard notches.x != 0 || notches.y != 0 else { return nil }
        return notches
    }

    private func press(_ button: MouseButton, _ event: NSEvent) {
        guard let point = pixel(of: event) else { return }
        guard !refusesPointer else { return refused() }
        pressed.insert(button)
        input(.action(.buttonDown(button, at: point)))
    }

    // Wherever it comes up, at the display's edge off the view, or over a sibling window the drag went on to.
    private func release(_ button: MouseButton, _ event: NSEvent) {
        guard pressed.remove(button) != nil, let point = dragPixel(of: event) else { return }
        input(.action(.buttonUp(button, at: point)))
    }

    private func drag(_ event: NSEvent) {
        guard !pressed.isEmpty, let point = dragPixel(of: event) else { return }
        input(.action(.move(to: point)))
    }

    private func pixel(of event: NSEvent) -> DisplayPoint? {
        guard let shown else { return nil }
        return Self.pixel(
            at: convert(event.locationInWindow, from: nil), in: bounds, flipped: isFlipped, width: shown.width,
            height: shown.height)?.on(index)
    }

    private func nearestPixel(of event: NSEvent) -> DisplayPoint? {
        guard let shown else { return nil }
        return Self.nearestPixel(
            at: convert(event.locationInWindow, from: nil), in: bounds, flipped: isFlipped, width: shown.width,
            height: shown.height)?.on(index)
    }

    // AppKit sends a drag to the view where its button went down: off the view, over another of the machine's display
    // windows it goes on there, and over none it stays at this display's edge.
    private func dragPixel(of event: NSEvent) -> DisplayPoint? {
        if pixel(of: event) == nil, let window, let siblingPoint = hooks.siblingPoint,
            let point = siblingPoint(window.convertPoint(toScreen: event.locationInWindow))
        {
            return point
        }
        return nearestPixel(of: event)
    }

    // The guest pixel under a point of the view, nil off it.
    static func pixel(at location: CGPoint, in bounds: CGRect, flipped: Bool, width: Int, height: Int) -> DisplayPoint?
    {
        guard let (x, y) = position(of: location, in: bounds, flipped: flipped, width: width, height: height),
            (0..<Double(width)).contains(x), (0..<Double(height)).contains(y)
        else { return nil }
        return DisplayPoint(x: Int(x), y: Int(y))
    }

    // The nearest guest pixel, at the display's edge for a point off the view.
    static func nearestPixel(at location: CGPoint, in bounds: CGRect, flipped: Bool, width: Int, height: Int)
        -> DisplayPoint?
    {
        guard let (x, y) = position(of: location, in: bounds, flipped: flipped, width: width, height: height) else {
            return nil
        }
        return DisplayPoint(
            x: min(max(Int(x.rounded(.down)), 0), width - 1), y: min(max(Int(y.rounded(.down)), 0), height - 1))
    }

    private static func position(of location: CGPoint, in bounds: CGRect, flipped: Bool, width: Int, height: Int)
        -> (Double, Double)?
    {
        guard width > 0, height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let fromTop = flipped ? location.y - bounds.minY : bounds.maxY - location.y
        return (
            (location.x - bounds.minX) / bounds.width * Double(width), fromTop / bounds.height * Double(height)
        )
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
}
