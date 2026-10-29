import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// A recording's screen, decoded by ImageIO only as PNG and only at the size its index line gives (ADR-0107 point 12).
public enum PNGScreen {
    public static func image(from data: Data, width: Int, height: Int) -> CGImage? {
        // Only PNG, the type osmatesd wrote; any other reader of ImageIO stays out.
        let options = [kCGImageSourceAllowableTypes: [UTType.png.identifier as CFString]] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
            CGImageSourceGetType(source) as String? == UTType.png.identifier, CGImageSourceGetCount(source) == 1,
            let image = CGImageSourceCreateImageAtIndex(source, 0, options), image.width == width,
            image.height == height
        else { return nil }
        return image
    }
}
