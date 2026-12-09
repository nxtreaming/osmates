import AppKit
import Metal
import OSMatesSeamlessWire
import QuartzCore

// A seamless window's whole frame: the guest's pixels in a Metal layer at `content`, and clear borders around it that
// still take the pointer, so that Windows' own resize borders work (ADR-0249 point 8). Each frame is one blit of the
// crop from the display's surface into the layer's drawable, which keeps showing until the next.
@MainActor
public final class SeamlessContentView: NSView {
    public let id: UInt64
    let metalLayer = CAMetalLayer()
    // The content's shape under the layer, which the window's shadow follows.
    private let backdrop = CALayer()
    private(set) var crop = WirePixelRect(x: 0, y: 0, width: 0, height: 0)
    // Drawables the GPU has not presented yet; the layer has three.
    private(set) var inFlight = 0
    var cursor = NSCursor.arrow
    var pointer: (WirePointer) -> Void = { _ in }

    static let mostInFlight = 2

    init(id: UInt64, device: (any MTLDevice)?) {
        self.id = id
        super.init(frame: .zero)
        // The view hosts its layers and draws nothing itself.
        let root = CALayer()
        root.addSublayer(backdrop)
        root.addSublayer(metalLayer)
        layer = root
        wantsLayer = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        // A blit writes the drawable.
        metalLayer.framebufferOnly = false
        metalLayer.isOpaque = true
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.masksToBounds = true
        metalLayer.cornerCurve = .circular
        backdrop.backgroundColor = NSColor.black.cgColor
        backdrop.cornerCurve = .circular
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self))
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    public override var isOpaque: Bool { false }

    public override var acceptsFirstResponder: Bool { true }

    // A click on a window of an app in the background reaches the guest at once, as a drop-down's pick must.
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        metalLayer.contentsScale = window?.backingScaleFactor ?? 1
        backdrop.contentsScale = metalLayer.contentsScale
    }

    // `content` in the window's points from its bottom left; `crop` in the display's pixels.
    func place(content: WireRect, crop: WirePixelRect, cornerRadius: Double) {
        self.crop = crop
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let frame = CGRect(x: content.x, y: content.y, width: content.width, height: content.height)
        for layer in [backdrop, metalLayer] {
            layer.frame = frame
            layer.cornerRadius = cornerRadius
        }
        CATransaction.commit()
    }

    var isShown: Bool {
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        return window.occlusionState.contains(.visible)
    }

    var canDraw: Bool {
        isShown && inFlight < Self.mostInFlight
    }

    // What of the crop a display of `width` by `height` pixels holds, and where it lands in the drawable; nil for none.
    // A crop past the display's edge shows black there.
    struct Blit: Equatable {
        var source: WirePixelRect
        var destinationX: Int
        var destinationY: Int
        var clears: Bool
    }

    nonisolated static func blit(of crop: WirePixelRect, width: Int, height: Int) -> Blit? {
        let left = max(crop.x, 0)
        let top = max(crop.y, 0)
        let right = min(crop.x + crop.width, width)
        let bottom = min(crop.y + crop.height, height)
        guard crop.width > 0, crop.height > 0, right > left, bottom > top else { return nil }
        return Blit(
            source: WirePixelRect(x: left, y: top, width: right - left, height: bottom - top),
            destinationX: left - crop.x, destinationY: top - crop.y,
            clears: right - left != crop.width || bottom - top != crop.height)
    }

    // Encodes the crop's blit from the display's texture into the next drawable, and its present; false when it
    // encoded nothing.
    func encode(from texture: any MTLTexture, into buffer: any MTLCommandBuffer) -> Bool {
        guard let blit = Self.blit(of: crop, width: texture.width, height: texture.height) else { return false }
        let size = CGSize(width: crop.width, height: crop.height)
        if metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
        }
        guard let drawable = metalLayer.nextDrawable() else { return false }
        if blit.clears {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            pass.colorAttachments[0].storeAction = .store
            buffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        }
        guard let encoder = buffer.makeBlitCommandEncoder() else { return false }
        let source = blit.source
        encoder.copy(
            from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: source.x, y: source.y, z: 0),
            sourceSize: MTLSize(width: source.width, height: source.height, depth: 1), to: drawable.texture,
            destinationSlice: 0, destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: blit.destinationX, y: blit.destinationY, z: 0))
        encoder.endEncoding()
        buffer.present(drawable)
        inFlight += 1
        return true
    }

    func presented() {
        inFlight = max(inFlight - 1, 0)
    }

    // MARK: - The pointer

    public override func cursorUpdate(with event: NSEvent) {
        cursor.set()
    }

    public override func mouseEntered(with event: NSEvent) {
        if NSApp.isActive {
            cursor.set()
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        if NSApp.isActive {
            cursor.set()
        }
        send(.move, event)
    }

    public override func mouseDown(with event: NSEvent) {
        send(.down, event, button: event.buttonNumber)
    }

    public override func rightMouseDown(with event: NSEvent) {
        send(.down, event, button: event.buttonNumber)
    }

    public override func otherMouseDown(with event: NSEvent) {
        send(.down, event, button: event.buttonNumber)
    }

    public override func mouseUp(with event: NSEvent) {
        send(.up, event, button: event.buttonNumber)
    }

    public override func rightMouseUp(with event: NSEvent) {
        send(.up, event, button: event.buttonNumber)
    }

    public override func otherMouseUp(with event: NSEvent) {
        send(.up, event, button: event.buttonNumber)
    }

    public override func mouseDragged(with event: NSEvent) {
        send(.drag, event, button: event.buttonNumber)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        send(.drag, event, button: event.buttonNumber)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        send(.drag, event, button: event.buttonNumber)
    }

    // A trackpad's momentum goes too, as the machine window's does.
    public override func scrollWheel(with event: NSEvent) {
        let phase = event.phase.isEmpty ? event.momentumPhase : event.phase
        send(
            .scroll, event, deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas, phase: phase.rawValue)
    }

    public override func magnify(with event: NSEvent) {
        send(.magnify, event, deltaX: event.magnification, phase: event.phase.rawValue)
    }

    // Keys reach the worker through the host's monitor before AppKit dispatches them; what is left is the menus'.
    public override func keyDown(with event: NSEvent) {}

    public override func keyUp(with event: NSEvent) {}

    public override func flagsChanged(with event: NSEvent) {}

    private func send(
        _ kind: WirePointer.Kind, _ event: NSEvent, button: Int? = nil, deltaX: Double = 0, deltaY: Double = 0,
        precise: Bool = false, phase: UInt = 0
    ) {
        guard let window else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        let clicks = kind == .down || kind == .up ? event.clickCount : 0
        pointer(
            WirePointer(
                kind: kind, button: button, x: point.x, y: point.y, deltaX: deltaX, deltaY: deltaY, precise: precise,
                phase: phase, window: id, clickCount: clicks))
    }
}
