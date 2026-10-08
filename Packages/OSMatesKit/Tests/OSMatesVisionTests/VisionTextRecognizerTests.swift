import CoreGraphics
import CoreText
import Darwin
import Foundation
import ImageIO
import OSMatesDomain
import OSMatesVision
import Testing

// Vision's text recognition fails in a virtual Mac, as GitHub's hosted runners are.
private let runsInVirtualMac: Bool = {
    var present: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0 && present != 0
}()

@Suite(.enabled(if: !runsInVirtualMac, "Vision reads no text in a virtual Mac."))
struct VisionTextRecognizerTests {
    // Black text on white at a known place, in an image of 800 by 400 pixels.
    static func image(_ text: String, at origin: CGPoint) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
        let font = CTFontCreateWithName("Helvetica" as CFString, 48, nil)
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font]))
        // Core Graphics counts rows from the bottom.
        context.textPosition = CGPoint(x: origin.x, y: 400 - origin.y)
        CTLineDraw(line, context)
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func findsTextAndItsBoxFromTheTopLeft() async throws {
        let lines = try await VisionTextRecognizer().recognizeText(
            in: Self.image("Hello OSMates", at: CGPoint(x: 100, y: 300)))

        let line = try #require(lines.first { $0.text.contains("OSMates") })
        #expect(line.confidence > 0.5)
        #expect((80...120).contains(line.x))
        // The baseline is at row 300, so the box ends near it and starts about a cap height above.
        #expect((240...300).contains(line.y))
        #expect(line.y + line.height > 280)
    }
}
