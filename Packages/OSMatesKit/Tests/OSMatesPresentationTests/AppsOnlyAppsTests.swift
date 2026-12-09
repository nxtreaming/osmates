import CoreGraphics
import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing
import UniformTypeIdentifiers

// The Dock menu's apps and a launcher's paste (ADR-0249 points 2 and 11).
@Suite(.timeLimit(.minutes(1))) struct AppsOnlyAppsTests {
    static func image(width: Int, height: Int, as type: UTType) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func theMenuSortsByNameAndEscapesIt() {
        let items = AppsOnlyApps.menu([
            GuestApp(id: "b", name: "paint", icon: String(repeating: "0", count: 64)),
            GuestApp(id: "a", name: "Calculator\nNow", icon: String(repeating: "0", count: 64)),
            GuestApp(id: "c", name: "Notepad 10", icon: String(repeating: "0", count: 64)),
            GuestApp(id: "d", name: "Notepad 9", icon: String(repeating: "0", count: 64)),
            GuestApp(id: "b", name: "Paint again", icon: String(repeating: "0", count: 64)),
        ])
        #expect(items.map(\.app) == ["a", "d", "c", "b"])
        #expect(items.first?.title == GuestText.escaped("Calculator\nNow"))
        #expect(!(items.first?.title.contains("\n") ?? true))
    }

    @Test func filesGoAlone() async {
        let pasted = await AppsOnlyApps.pasted(
            text: "names", image: nil, files: ["/tmp/a.txt"], concealed: false, changeCount: 4)
        #expect(pasted.content == ClipboardContent(files: ["/tmp/a.txt"]))
        #expect(pasted.changeCount == 4)
    }

    @Test func textAndAPNGGoTogether() async throws {
        let png = try Self.image(width: 3, height: 2, as: .png)
        let pasted = await AppsOnlyApps.pasted(text: "hi", image: png, files: [], concealed: true, changeCount: 1)
        #expect(pasted.content.text == "hi")
        let image = try ClipboardImage(png: png)
        #expect(pasted.content.image == image)
        #expect(pasted.isConcealed)
    }

    @Test func aTIFFBecomesAPNGWithinTheLimits() async throws {
        let tiff = try Self.image(width: 4, height: 3, as: .tiff)
        let pasted = await AppsOnlyApps.pasted(text: nil, image: tiff, files: [], concealed: false, changeCount: 1)
        let image = try #require(pasted.content.image)
        #expect(image.width == 4 && image.height == 3)
        let wide = try Self.image(width: ClipboardLimits.maximumSide + 1, height: 1, as: .tiff)
        let left = await AppsOnlyApps.pasted(text: "x", image: wide, files: [], concealed: false, changeCount: 1)
        #expect(left.content == ClipboardContent(text: "x"))
        #expect(left.leftOut.map(\.part) == [.image])
    }
}
