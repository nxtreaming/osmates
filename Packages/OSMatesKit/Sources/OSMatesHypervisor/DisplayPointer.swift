import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesScanout

// The person's pointer from windows that show parts of the display, at its pixels, as the display's view sends its
// own: the same window input, the wheel's notches carried the same way, and the guest's cursor shape for the Mac's
// pointer (ADR-0249 point 11).
@MainActor
public final class DisplayPointer {
    private let display: MachineDisplay
    private let index: Int
    private let input: @Sendable (WindowInput) -> Void
    private let wheelResolution: @Sendable (_ ofMouse: Bool) -> USBInput.WheelResolution
    public let cursorShapes: GuestCursorShapes?
    private var scrolled = ScrollAccumulator()
    private var pinching: DisplayPoint?

    init(
        display: MachineDisplay, index: Int, input: @escaping @Sendable (WindowInput) -> Void,
        wheelResolution: @escaping @Sendable (_ ofMouse: Bool) -> USBInput.WheelResolution,
        cursorShapes: GuestCursorShapes?
    ) {
        self.display = display
        self.index = index
        self.input = input
        self.wheelResolution = wheelResolution
        self.cursorShapes = cursorShapes
    }

    // The size the display shows now, in its pixels.
    public var size: (width: Int, height: Int)? {
        display.size
    }

    // The nearest pixel of the display, which a point past its edge comes to.
    public func clamped(_ point: DisplayPoint) -> DisplayPoint? {
        guard let size, size.width > 0, size.height > 0 else { return nil }
        return DisplayPoint(
            x: min(max(point.x, 0), size.width - 1), y: min(max(point.y, 0), size.height - 1), display: index)
    }

    public func move(to point: DisplayPoint) {
        guard let point = clamped(point) else { return }
        input(.action(.move(to: point)))
    }

    public func press(_ button: MouseButton, at point: DisplayPoint) {
        guard let point = clamped(point) else { return }
        input(.action(.buttonDown(button, at: point)))
    }

    public func release(_ button: MouseButton, at point: DisplayPoint) {
        guard let point = clamped(point) else { return }
        input(.action(.buttonUp(button, at: point)))
    }

    // `pixelsPerPoint`: the display's pixels a point of the window that sent it shows.
    public func scroll(
        deltaX: Double, deltaY: Double, isPrecise: Bool, begins: Bool, pixelsPerPoint: Double, at point: DisplayPoint
    ) {
        let notches = scrolled.add(
            deltaX: deltaX, deltaY: deltaY, isPrecise: isPrecise, beginsGesture: begins,
            pixelsPerPoint: pixelsPerPoint, scale: display.scale, resolution: wheelResolution(false))
        guard notches.x != 0 || notches.y != 0, let point = clamped(point) else { return }
        input(.action(.scroll(at: point, deltaX: notches.x, deltaY: notches.y, modifiers: [])))
    }

    // A pinch is Control and the vertical wheel at its first point, as on the display's view.
    public func pinch(magnification: Double, begins: Bool, ends: Bool, at point: DisplayPoint) {
        let notches = scrolled.zoom(
            magnification: magnification, beginsGesture: begins, resolution: wheelResolution(false))
        if notches != 0, let point = pinching ?? clamped(point) {
            pinching = ends ? nil : point
            input(.pointer(.zoom(at: point, notches: notches, ends: ends)))
        } else if ends, let point = pinching {
            pinching = nil
            input(.pointer(.zoom(at: point, notches: 0, ends: true)))
        }
    }
}
