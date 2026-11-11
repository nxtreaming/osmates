import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import QuartzCore

// The view that takes the person's pointer and the focus, and over it the GPU's display, a sibling events pass through.
final class AcceleratedDisplayView: NSView {
    let inputView: AcceleratedInputView
    let scanout: ScanoutView

    init(_ inputView: AcceleratedInputView, gpu: VirglGPU) {
        self.inputView = inputView
        scanout = ScanoutView(gpu: gpu)
        super.init(frame: .zero)
        for view in [inputView, scanout] {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func stop() {
        scanout.stop()
    }
}

// The person's pointer over the accelerated GPU's display, as the window's input to the machine: moves, buttons and
// the wheel at the guest's pixel under the pointer, which the guest agent's tablet takes (ADR-0175). The scanout fills
// the view, so its bounds are the whole display. Keys come from the window's capture, never through this view.
public final class AcceleratedInputView: NSView {
    private let input: @Sendable (WindowInput) -> Void
    // The display's size and scale now, which the machine sets at each change.
    var shown: DisplaySpec?
    private var pressed: Set<MouseButton> = []

    // While an agent drives the machine the guest's pointer is the agent's, so the Mac's shows over the display
    // (ADR-0085).
    public var showsMacPointer = false {
        didSet {
            guard showsMacPointer != oldValue else { return }
            window?.invalidateCursorRects(for: self)
        }
    }

    init(shown: DisplaySpec?, input: @escaping @Sendable (WindowInput) -> Void) {
        self.shown = shown
        self.input = input
        super.init(frame: .zero)
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func keyDown(with event: NSEvent) {}

    public override func keyUp(with event: NSEvent) {}

    public override func flagsChanged(with event: NSEvent) {}

    // The guest draws its own pointer into the display.
    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: showsMacPointer ? .arrow : Self.hidden)
    }

    private static let hidden = NSCursor(
        image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)

    public override func mouseMoved(with event: NSEvent) {
        guard let point = pixel(of: event) else { return }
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
        pressed.insert(button)
        input(.action(.buttonDown(button, at: point)))
    }

    // Wherever it comes up, at the display's edge off the view.
    private func release(_ button: MouseButton, _ event: NSEvent) {
        guard pressed.remove(button) != nil, let point = nearestPixel(of: event) else { return }
        input(.action(.buttonUp(button, at: point)))
    }

    private func drag(_ event: NSEvent) {
        guard !pressed.isEmpty, let point = nearestPixel(of: event) else { return }
        input(.action(.move(to: point)))
    }

    private func pixel(of event: NSEvent) -> DisplayPoint? {
        guard let shown else { return nil }
        return Self.pixel(
            at: convert(event.locationInWindow, from: nil), in: bounds, flipped: isFlipped, width: shown.width,
            height: shown.height)
    }

    private func nearestPixel(of event: NSEvent) -> DisplayPoint? {
        guard let shown else { return nil }
        return Self.nearestPixel(
            at: convert(event.locationInWindow, from: nil), in: bounds, flipped: isFlipped, width: shown.width,
            height: shown.height)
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

// The Metal layer the display is drawn on, at the window's pixels, refreshed with the screen it is on.
final class ScanoutView: NSView {
    let presenter: ScanoutPresenter
    private var link: CADisplayLink?

    init(gpu: VirglGPU) {
        presenter = ScanoutPresenter(gpu: gpu)
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        presenter.isVisible = { [weak self] in
            self?.window.map { $0.occlusionState.contains(.visible) && !$0.isMiniaturized } ?? false
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func makeBackingLayer() -> CALayer {
        presenter.layer
    }

    override var isOpaque: Bool { true }

    // The person's pointer goes to the input view beneath.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        sizeDrawable()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        sizeDrawable()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        sizeDrawable()
        guard window != nil else { return }
        let link = displayLink(target: presenter, selector: #selector(ScanoutPresenter.step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func sizeDrawable() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        presenter.layer.contentsScale = scale
        presenter.layer.drawableSize = ScanoutLayout.drawableSize(of: bounds.size, scale: scale)
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}
