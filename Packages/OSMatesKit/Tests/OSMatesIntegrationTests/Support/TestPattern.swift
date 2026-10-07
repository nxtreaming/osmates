import CoreGraphics
import Foundation
import ImageIO
import Testing

/// The pattern the test guest draws on its display: a dark blue screen with a 100 x 100 yellow square whose
/// top-left corner is at (200, 100) (scripts/test-guest/init).
enum TestPattern {
    /// The bounding box of the yellow square in an image of the display.
    static func yellowSquare(in image: CGImage) throws -> CGRect? {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var box: CGRect?
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                guard pixels[index] > 200, pixels[index + 1] > 170, pixels[index + 2] < 60 else { continue }
                box = (box ?? CGRect(x: x, y: y, width: 1, height: 1)).union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return box
    }

    static func image(fromPNG data: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }
}
