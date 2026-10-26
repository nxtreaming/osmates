import CoreGraphics
import Foundation
import OSMatesDomain

// On whole backing pixels, so that a sharp display stays sharp (ADR-0048).
public enum DisplayLayout {
    public static func frame(width: Int, height: Int, in bounds: CGRect, backingScale: CGFloat) -> CGRect {
        guard width > 0, height > 0, bounds.width > 0, bounds.height > 0, backingScale > 0 else { return bounds }
        let scale = min(bounds.width / CGFloat(width), bounds.height / CGFloat(height))
        let size = CGSize(
            width: pixels(CGFloat(width) * scale, backingScale), height: pixels(CGFloat(height) * scale, backingScale))
        return CGRect(
            x: bounds.minX + pixels((bounds.width - size.width) / 2, backingScale),
            y: bounds.minY + pixels((bounds.height - size.height) / 2, backingScale),
            width: size.width, height: size.height)
    }

    // The centre of a guest pixel in the frame above, y up, where the agent's pointer points (ADR-0085).
    public static func point(
        ofPixel pixel: DisplayPoint, width: Int, height: Int, in bounds: CGRect, backingScale: CGFloat
    ) -> CGPoint {
        let frame = frame(width: width, height: height, in: bounds, backingScale: backingScale)
        guard width > 0, height > 0 else { return CGPoint(x: frame.midX, y: frame.midY) }
        return CGPoint(
            x: frame.minX + (CGFloat(pixel.x) + 0.5) / CGFloat(width) * frame.width,
            y: frame.maxY - (CGFloat(pixel.y) + 0.5) / CGFloat(height) * frame.height)
    }

    private static func pixels(_ points: CGFloat, _ backingScale: CGFloat) -> CGFloat {
        (points * backingScale).rounded() / backingScale
    }
}
