import CoreGraphics
import Foundation
import ImageIO
import OSMatesPlatform
import Testing
import UniformTypeIdentifiers

// A recording's screen decodes only as PNG and only at its index's size (ADR-0107 point 12).
@Suite struct PNGScreenTests {
    static func image(_ type: UTType, width: Int = 4, height: Int = 2) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data as CFMutableData, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func decodesAPNGOfItsSize() throws {
        let image = try #require(PNGScreen.image(from: try Self.image(.png), width: 4, height: 2))
        #expect(image.width == 4 && image.height == 2)
    }

    @Test func refusesAJPEG() throws {
        #expect(PNGScreen.image(from: try Self.image(.jpeg), width: 4, height: 2) == nil)
        #expect(PNGScreen.image(from: try Self.image(.tiff), width: 4, height: 2) == nil)
        #expect(PNGScreen.image(from: Data("not an image".utf8), width: 4, height: 2) == nil)
    }

    @Test func refusesAnotherSize() throws {
        #expect(PNGScreen.image(from: try Self.image(.png), width: 2, height: 4) == nil)
    }
}
