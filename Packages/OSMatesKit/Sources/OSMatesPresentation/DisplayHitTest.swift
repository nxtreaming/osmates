import CoreGraphics
import Foundation
import OSMatesDomain

// Where a drag that left its display's window goes on, as AppKit keeps sending it to the view where its button went
// down: over another of the machine's display windows, that display's pixel; over none, the nearest pixel at the edge
// of the display it left (ADR-0226).
public enum DisplayHitTest {
    // A display as a window shows it: the frame of its picture on the screens, in points with y up, and its size in
    // pixels.
    public struct Target: Equatable, Sendable {
        public var display: Int
        public var frame: CGRect
        public var width: Int
        public var height: Int

        public init(display: Int, frame: CGRect, width: Int, height: Int) {
            self.display = display
            self.frame = frame
            self.width = width
            self.height = height
        }

        // The pixel under a point of its frame; nil off it.
        public func pixel(at point: CGPoint) -> DisplayPoint? {
            guard frame.contains(point), width > 0, height > 0 else { return nil }
            return clamped(point)
        }

        // The pixel nearest a point, at the frame's edge for one off it.
        public func clamped(_ point: CGPoint) -> DisplayPoint {
            let scale = frame.width / CGFloat(max(width, 1))
            let x = Int(((point.x - frame.minX) / scale).rounded(.down))
            let y = Int((CGFloat(height) - (point.y - frame.minY) / scale).rounded(.down))
            return DisplayPoint(x: min(max(x, 0), width - 1), y: min(max(y, 0), height - 1), display: display)
        }
    }

    public static func point(at location: CGPoint, leaving origin: Target, among others: [Target]) -> DisplayPoint {
        if let own = origin.pixel(at: location) {
            return own
        }
        for target in others where target.display != origin.display {
            if let point = target.pixel(at: location) {
                return point
            }
        }
        return origin.clamped(location)
    }
}
