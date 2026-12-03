import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import OSMatesPlatform
import Testing
import UniformTypeIdentifiers

// A recording's screen decodes only as PNG and only at its index's size (ADR-0107 point 12), by ImageIO's allow list on
// macOS 27 and by the signature before it, which macOS 27 runs too (ADR-0221).
@Suite struct PNGScreenTests {
    static let macOSes = [HostMacOS.floor, HostMacOS.everyFeature]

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

    @Test(arguments: macOSes)
    func decodesAPNGOfItsSize(macOS: HostMacOS) throws {
        let image = try #require(PNGScreen.image(from: try Self.image(.png), width: 4, height: 2, macOS: macOS))
        #expect(image.width == 4 && image.height == 2)
    }

    @Test(arguments: macOSes)
    func refusesAJPEG(macOS: HostMacOS) throws {
        for type in [UTType.jpeg, .tiff, .gif] {
            #expect(PNGScreen.image(from: try Self.image(type), width: 4, height: 2, macOS: macOS) == nil, "\(type)")
        }
        #expect(PNGScreen.image(from: Data("not an image".utf8), width: 4, height: 2, macOS: macOS) == nil)
        let broken = Data(PNGSignature.bytes) + Data(repeating: 0, count: 64)
        #expect(PNGScreen.image(from: broken, width: 4, height: 2, macOS: macOS) == nil)
    }

    @Test(arguments: macOSes)
    func refusesAnotherSize(macOS: HostMacOS) throws {
        #expect(PNGScreen.image(from: try Self.image(.png), width: 2, height: 4, macOS: macOS) == nil)
    }
}
