#if DEBUG
    import CoreGraphics
    import Foundation

    // A window's own pixel in a capture of it, for the app window spike's hit test (ADR-0202 point 6).
    public enum WindowPixel {
        // `point` is in the window's coordinates, y up; nil off the image or for pixels
        // that are not four 8-bit samples.
        public static func alpha(of image: CGImage, at point: CGPoint, inWindowOf size: CGSize) -> UInt8? {
            guard size.width > 0, size.height > 0, image.bitsPerPixel == 32, image.bitsPerComponent == 8,
                let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data)
            else { return nil }
            let x = Int((point.x / size.width * CGFloat(image.width)).rounded(.down))
            let y = Int(((size.height - point.y) / size.height * CGFloat(image.height)).rounded(.down))
            let offset = y * image.bytesPerRow + x * 4
            guard (0..<image.width).contains(x), (0..<image.height).contains(y), CFDataGetLength(data) >= offset + 4
            else { return nil }
            switch image.alphaInfo {
            case .first, .premultipliedFirst, .last, .premultipliedLast:
                // Alpha leads in memory for alpha first in big-endian or alpha last in little-endian.
                let alphaFirst = [.first, .premultipliedFirst].contains(image.alphaInfo)
                return bytes[offset + (alphaFirst != (image.byteOrderInfo == .order32Little) ? 0 : 3)]
            default:
                return 255
            }
        }
    }
#endif
