import Foundation

// A point of the Mac's screens in Cocoa points, y up, the menu bar screen's bottom left at the origin.
public struct MacPoint: Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

// Pixels on each side of a rectangle.
public struct PixelInsets: Hashable, Sendable {
    public var left: Int
    public var top: Int
    public var right: Int
    public var bottom: Int

    public init(left: Int, top: Int, right: Int, bottom: Int) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    public static let zero = PixelInsets(left: 0, top: 0, right: 0, bottom: 0)

    // What a display of `width` by `height` has outside its work area, such as Windows' taskbar; none for a work area
    // past the display.
    public init(outside workArea: GuestWindowList.Frame, width: Int, height: Int) {
        self.init(
            left: max(0, workArea.left), top: max(0, workArea.top), right: max(0, width - workArea.right),
            bottom: max(0, height - workArea.bottom))
    }
}

// The guest's desktop on one Mac screen in the apps-only view: the display's work area fills the screen's visible
// frame at the machine's scale, centred where the display's rule keeps it smaller or larger, and the taskbar lies past
// the visible frame (ADR-0249 point 3). A guest pixel (x, y) is the Mac point (origin.x + x / scale, origin.y - y /
// scale).
public struct SeamlessLayout: Hashable, Sendable {
    public var visibleFrame: MacRect
    public var scale: Int
    public var displayWidth: Int
    public var displayHeight: Int
    // Display-relative pixels; the whole display when the guest names none.
    public var workArea: GuestWindowList.Frame
    // The Mac point at the display's top left corner.
    public private(set) var origin: MacPoint

    public init(
        visibleFrame: MacRect, scale: Int, displayWidth: Int, displayHeight: Int, workArea: GuestWindowList.Frame?
    ) {
        let scale = max(scale, 1)
        let work =
            workArea ?? GuestWindowList.Frame(left: 0, top: 0, right: displayWidth, bottom: displayHeight)
        self.visibleFrame = visibleFrame
        self.scale = scale
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.workArea = work
        // In whole pixels, so the display's pixels stay on the screen's.
        let spareX = Self.pixels(visibleFrame.width, scale) - work.width
        let spareY = Self.pixels(visibleFrame.height, scale) - work.height
        let points = Double(scale)
        let left = visibleFrame.x + Double(spareX.floorHalf) / points
        let top = visibleFrame.maxY - Double(spareY.floorHalf) / points
        origin = MacPoint(x: left - Double(work.left) / points, y: top + Double(work.top) / points)
    }

    // The display size whose work area is the visible frame, with `outside` the pixels the last list's work area left
    // on each side, within the engine's rule for Windows (ADR-0044, ADR-0206): what does not fit is made smaller or
    // larger, and the layout centres it.
    public static func displaySize(
        visibleWidth: Double, visibleHeight: Double, scale: Int, outside: PixelInsets = .zero
    ) -> (width: Int, height: Int) {
        let scale = max(scale, 1)
        let limits = DisplaySpec.limits(engine: .hypervisor, system: .windows, scale: scale)
        var width = pixels(visibleWidth, scale) + max(0, outside.left) + max(0, outside.right)
        var height = pixels(visibleHeight, scale) + max(0, outside.top) + max(0, outside.bottom)
        width = min(max(width / limits.step * limits.step, limits.widths.lowerBound), limits.widths.upperBound)
        height = min(
            max(height / limits.heightStep * limits.heightStep, limits.heights.lowerBound), limits.heights.upperBound)
        if let most = limits.pixels, width * height > most {
            let shrink = (Double(most) / Double(width * height)).squareRoot()
            width = max(Int(Double(width) * shrink) / limits.step * limits.step, limits.widths.lowerBound)
            height = max(
                Int(Double(height) * shrink) / limits.heightStep * limits.heightStep, limits.heights.lowerBound)
        }
        return (width, height)
    }

    // A display-relative frame in Mac points.
    public func macRect(of frame: GuestWindowList.Frame) -> MacRect {
        let points = Double(scale)
        return MacRect(
            x: origin.x + Double(frame.left) / points, y: origin.y - Double(frame.bottom) / points,
            width: Double(frame.width) / points, height: Double(frame.height) / points)
    }

    // The middle of a pixel.
    public func macPoint(of pixel: DisplayPoint) -> MacPoint {
        let points = Double(scale)
        return MacPoint(x: origin.x + (Double(pixel.x) + 0.5) / points, y: origin.y - (Double(pixel.y) + 0.5) / points)
    }

    // The pixel under a Mac point, on the display or past its edges: the caller clamps.
    public func displayPoint(of point: MacPoint) -> DisplayPoint {
        let points = Double(scale)
        return DisplayPoint(
            x: Self.whole((point.x - origin.x) * points), y: Self.whole((origin.y - point.y) * points))
    }

    // The part of a display-relative frame on the display, cut to the size the host shows, never the size the guest
    // names (ADR-0249 point 6); nil when none of it is.
    public func crop(_ frame: GuestWindowList.Frame) -> DisplayRect? {
        let left = max(frame.left, 0)
        let top = max(frame.top, 0)
        let right = min(frame.right, displayWidth)
        let bottom = min(frame.bottom, displayHeight)
        guard right > left, bottom > top else { return nil }
        return DisplayRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    private static func pixels(_ points: Double, _ scale: Int) -> Int {
        whole(points * Double(scale))
    }

    // Rounded down, within what a display's coordinates can be.
    private static func whole(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(max(value, -1e9), 1e9).rounded(.down))
    }
}

extension Int {
    // Half, rounded down for odd and negative numbers alike.
    fileprivate var floorHalf: Int {
        self >= 0 ? self / 2 : -((-self + 1) / 2)
    }
}
