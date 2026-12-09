import CoreGraphics
import OSMatesDomain

// Maps a display view's points, y up, to the display's pixels, y down; a Debug build's crop fills the view (ADR-0202).
enum DisplayMapping: Equatable {
    case whole(width: Int, height: Int)
    #if DEBUG
        case crop(DisplayRect)
    #endif

    var shown: DisplayRect {
        switch self {
        case .whole(let width, let height): DisplayRect(x: 0, y: 0, width: width, height: height)
        #if DEBUG
            case .crop(let rect): rect
        #endif
        }
    }

    func frame(in bounds: CGRect) -> CGRect? {
        switch self {
        case .whole(let width, let height):
            return FramebufferView.frame(of: width, height, in: bounds)
        #if DEBUG
            case .crop(let rect):
                guard rect.width > 0, rect.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
                return bounds
        #endif
        }
    }

    func pixel(at location: CGPoint, in bounds: CGRect) -> DisplayPoint? {
        switch self {
        case .whole(let width, let height):
            return FramebufferView.pixel(at: location, in: bounds, width: width, height: height)
        #if DEBUG
            case .crop:
                guard let point = position(of: location, in: bounds), shown.contains(point) else { return nil }
                return point
        #endif
        }
    }

    func nearestPixel(at location: CGPoint, in bounds: CGRect) -> DisplayPoint? {
        switch self {
        case .whole(let width, let height):
            return FramebufferView.nearestPixel(at: location, in: bounds, width: width, height: height)
        #if DEBUG
            case .crop:
                guard let point = position(of: location, in: bounds) else { return nil }
                let shown = shown
                return DisplayPoint(
                    x: min(max(point.x, shown.x), shown.maxX - 1), y: min(max(point.y, shown.y), shown.maxY - 1))
        #endif
        }
    }

    func point(of pixel: DisplayPoint, in bounds: CGRect) -> CGPoint? {
        let shown = shown
        guard let frame = frame(in: bounds), shown.width > 0, shown.height > 0 else { return nil }
        let x = min(max(pixel.x, shown.x), shown.maxX - 1) - shown.x
        let y = min(max(pixel.y, shown.y), shown.maxY - 1) - shown.y
        let scaleX = frame.width / CGFloat(shown.width)
        let scaleY = frame.height / CGFloat(shown.height)
        return CGPoint(
            x: frame.minX + (CGFloat(x) + 0.5) * scaleX, y: frame.maxY - (CGFloat(y) + 0.5) * scaleY)
    }

    func pixelsPerPoint(in bounds: CGRect) -> Double {
        guard let frame = frame(in: bounds), frame.width > 0 else { return 1 }
        return Double(shown.width) / frame.width
    }

    #if DEBUG
        // In the contents' unit square, y grows up from the image's bottom in a layer that is not flipped.
        func contentsRect(width: Int, height: Int) -> CGRect {
            guard case .crop(let rect) = self, width > 0, height > 0 else {
                return CGRect(x: 0, y: 0, width: 1, height: 1)
            }
            let (width, height) = (CGFloat(width), CGFloat(height))
            return CGRect(
                x: CGFloat(rect.x) / width, y: (height - CGFloat(rect.maxY)) / height,
                width: CGFloat(rect.width) / width, height: CGFloat(rect.height) / height)
        }

        private func position(of location: CGPoint, in bounds: CGRect) -> DisplayPoint? {
            let shown = shown
            guard let frame = frame(in: bounds) else { return nil }
            let x = ((location.x - frame.minX) * CGFloat(shown.width) / frame.width).rounded(.down)
            let y = ((frame.maxY - location.y) * CGFloat(shown.height) / frame.height).rounded(.down)
            guard x.isFinite, y.isFinite, abs(x) < 1e9, abs(y) < 1e9 else { return nil }
            return DisplayPoint(x: shown.x + Int(x), y: shown.y + Int(y))
        }
    #endif
}
