import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import UniformTypeIdentifiers

// An image as the agent moves it: 32-bit BGRA, top-down and premultiplied, in sRGB (ADR-0045).
enum ClipboardPixels {
    private static let bitmapInfo =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private static var sRGB: CGColorSpace {
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    // The Mac's own image, which may be in another color space, drawn in sRGB. An MCP client's bytes reach ImageIO's
    // PNG reader alone: by ImageIO's allow list from macOS 27 on, by the signature before (ADR-0221).
    static func bgra(
        fromPNG png: Data, macOS: HostMacOS = HostMacOS(ProcessInfo.processInfo.operatingSystemVersion)
    ) throws -> (pixels: Data, width: Int, height: Int) {
        let options: CFDictionary?
        if macOS.has(.imageTypeAllowList), #available(macOS 27.0, *) {
            options = [kCGImageSourceAllowableTypes: [UTType.png.identifier as CFString]] as CFDictionary
        } else {
            guard PNGSignature.starts(png) else { throw ClipboardError.notAPNG }
            options = nil
        }
        guard let source = CGImageSourceCreateWithData(png as CFData, options),
            CGImageSourceGetType(source) as String? == UTType.png.identifier, CGImageSourceGetCount(source) >= 1,
            let image = CGImageSourceCreateImageAtIndex(source, 0, options)
        else { throw ClipboardError.notAPNG }
        guard ClipboardLimits.imageFits(width: image.width, height: image.height) else {
            throw ClipboardError.imageTooLarge(width: image.width, height: image.height)
        }
        var pixels = Data(count: image.width * image.height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: sRGB, bitmapInfo: bitmapInfo)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { throw ClipboardError.notAPNG }
        return (pixels, image.width, image.height)
    }

    static func png(fromBGRA pixels: Data, width: Int, height: Int) throws -> Data {
        guard ClipboardLimits.imageFits(width: width, height: height), pixels.count == width * height * 4,
            let provider = CGDataProvider(data: pixels as CFData),
            let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: sRGB, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent)
        else { throw ClipboardError.malformed("an image of \(width) x \(height) pixels in \(pixels.count) bytes") }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw ClipboardError.notAPNG }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ClipboardError.notAPNG }
        return data as Data
    }
}
