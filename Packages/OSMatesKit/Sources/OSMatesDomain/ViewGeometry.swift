import Foundation

public struct ViewRect: Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public func contains(x pointX: Double, y pointY: Double) -> Bool {
        pointX >= x && pointX < maxX && pointY >= y && pointY < maxY
    }
}

// Where a frame's image lies in the display, and how the viewer's points become the display's pixels. One rule on
// both Macs, so no scale between the guest's display and the viewer's window enters a point (ADR-0174).
public enum ViewGeometry {
    // The mode centred at aspect fit, with real edges; at the display's own aspect, the whole display.
    public static func placement(mode: ViewPixels, display: ViewPixels) -> ViewRect {
        let whole = ViewRect(x: 0, y: 0, width: Double(display.width), height: Double(display.height))
        guard mode.width * display.height != mode.height * display.width else { return whole }
        return fit(width: Double(mode.width), height: Double(mode.height), in: whole)
    }

    // The video at the mode's aspect, fitted and centred in the viewer's bounds.
    public static func video(mode: ViewPixels, in bounds: ViewRect) -> ViewRect {
        fit(width: Double(mode.width), height: Double(mode.height), in: bounds)
    }

    // A point in the viewer's video as the display's pixel under it: through the placement, then clamped into the
    // display. A press outside the video isn't sent, which `contains` says before.
    public static func displayPoint(
        x: Double, y: Double, video: ViewRect, placement: ViewRect, display: ViewPixels
    ) -> DisplayPoint {
        let fx = video.width > 0 ? (x - video.x) / video.width : 0
        let fy = video.height > 0 ? (y - video.y) / video.height : 0
        let px = (placement.x + fx * placement.width).rounded(.down)
        let py = (placement.y + fy * placement.height).rounded(.down)
        return DisplayPoint(x: clamp(px, below: display.width), y: clamp(py, below: display.height))
    }

    // A point the viewer clamps to the video's edge first, as a move, a drag or an up is.
    public static func clampedDisplayPoint(
        x: Double, y: Double, video: ViewRect, placement: ViewRect, display: ViewPixels
    ) -> DisplayPoint {
        let inside = (
            min(max(x, video.x), video.maxX.nextDown), min(max(y, video.y), video.maxY.nextDown)
        )
        return displayPoint(x: inside.0, y: inside.1, video: video, placement: placement, display: display)
    }

    // The other way, for the agent's pointer: the centre of a display pixel in the video, at the video's edge for one
    // in the bars, where the view puts the guest's.
    public static func videoPoint(
        of point: DisplayPoint, video: ViewRect, placement: ViewRect
    ) -> (x: Double, y: Double) {
        let cx = min(max(Double(point.x) + 0.5, placement.x), placement.maxX)
        let cy = min(max(Double(point.y) + 0.5, placement.y), placement.maxY)
        let fx = placement.width > 0 ? (cx - placement.x) / placement.width : 0
        let fy = placement.height > 0 ? (cy - placement.y) / placement.height : 0
        return (video.x + fx * video.width, video.y + fy * video.height)
    }

    private static func fit(width: Double, height: Double, in bounds: ViewRect) -> ViewRect {
        guard width > 0, height > 0 else { return bounds }
        let scale = min(bounds.width / width, bounds.height / height)
        let fitted = (width * scale, height * scale)
        return ViewRect(
            x: bounds.x + (bounds.width - fitted.0) / 2, y: bounds.y + (bounds.height - fitted.1) / 2,
            width: fitted.0, height: fitted.1)
    }

    private static func clamp(_ value: Double, below limit: Int) -> Int {
        guard value.isFinite, limit > 0 else { return 0 }
        return Int(min(max(value, 0), Double(limit - 1)))
    }
}
