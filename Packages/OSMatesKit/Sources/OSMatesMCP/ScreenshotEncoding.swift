import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import UniformTypeIdentifiers

// Scales screenshots for models and encodes them. Models accept images up to a size, and smaller images cost fewer
// tokens; the tool result reports the scale so that the model can map its coordinates back.
enum ScreenshotEncoding {
    enum Format: String, Sendable, CaseIterable {
        case png, jpeg

        var mimeType: String { self == .png ? "image/png" : "image/jpeg" }
        var type: UTType { self == .png ? .png : .jpeg }
    }

    struct Encoded {
        var data: Data
        var width: Int
        var height: Int
    }

    // `region`, in display pixels, crops the screenshot first, as a zoom does.
    static func encode(_ screenshot: Screenshot, maxLongEdge: Int, format: Format, region: DisplayRegion? = nil)
        throws -> Encoded
    {
        guard let source = CGImageSourceCreateWithData(screenshot.png as CFData, nil),
            var image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw EncodingError.unreadable }
        if let region {
            guard
                let cropped = image.cropping(
                    to: CGRect(x: region.x, y: region.y, width: region.width, height: region.height))
            else { throw EncodingError.unreadable }
            image = cropped
        }
        let scale = min(1, Double(maxLongEdge) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))

        var output = image
        if width != image.width || height != image.height {
            guard
                let context = CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw EncodingError.unreadable }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { throw EncodingError.unreadable }
            output = scaled
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, format.type.identifier as CFString, 1, nil)
        else { throw EncodingError.unwritable }
        let properties = [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary
        CGImageDestinationAddImage(destination, output, format == .jpeg ? properties : nil)
        guard CGImageDestinationFinalize(destination) else { throw EncodingError.unwritable }
        return Encoded(data: data as Data, width: width, height: height)
    }

    enum EncodingError: Error, CustomStringConvertible {
        case unreadable, unwritable

        var description: String {
            self == .unreadable ? "The screenshot could not be read." : "The screenshot could not be encoded."
        }
    }
}
