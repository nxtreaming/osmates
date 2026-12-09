import CoreGraphics
import OSMatesDomain

// Maps a display view's points, y up, to the pixels of a display of `width` by `height`, y down, letterboxed.
struct DisplayMapping: Equatable {
    var width: Int
    var height: Int

    func frame(in bounds: CGRect) -> CGRect? {
        FramebufferView.frame(of: width, height, in: bounds)
    }

    func pixel(at location: CGPoint, in bounds: CGRect) -> DisplayPoint? {
        FramebufferView.pixel(at: location, in: bounds, width: width, height: height)
    }

    func nearestPixel(at location: CGPoint, in bounds: CGRect) -> DisplayPoint? {
        FramebufferView.nearestPixel(at: location, in: bounds, width: width, height: height)
    }

    func point(of pixel: DisplayPoint, in bounds: CGRect) -> CGPoint? {
        guard let frame = frame(in: bounds), width > 0, height > 0 else { return nil }
        let x = min(max(pixel.x, 0), width - 1)
        let y = min(max(pixel.y, 0), height - 1)
        let scaleX = frame.width / CGFloat(width)
        let scaleY = frame.height / CGFloat(height)
        return CGPoint(
            x: frame.minX + (CGFloat(x) + 0.5) * scaleX, y: frame.maxY - (CGFloat(y) + 0.5) * scaleY)
    }

    func pixelsPerPoint(in bounds: CGRect) -> Double {
        guard let frame = frame(in: bounds), frame.width > 0 else { return 1 }
        return Double(width) / frame.width
    }
}
