import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// A launcher's icon: the guest's 256 pixel icon with OSMates' own at a third of its size over the lower trailing corner,
// so a guest's app never looks like a Mac app. It is drawn from pixels osmatesd checked; nothing the guest sent is
// decoded (ADR-0249 point 12).
public enum LauncherIcon {
    public static let side = 256
    static let sizes = [16, 32, 64, 128, 256, 512]
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    // Premultiplied BGRA, top row first, as the agent sends it.
    static func guestImage(_ pixels: Data) -> CGImage? {
        guard pixels.count == side * side * 4, let provider = CGDataProvider(data: pixels as CFData),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider, decode: nil, shouldInterpolate: true,
            intent: .defaultIntent)
    }

    public static func image(guest: CGImage, badge: CGImage?, side: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: bitmapInfo)
        else { return nil }
        context.interpolationQuality = .high
        let length = CGFloat(side)
        context.draw(guest, in: CGRect(x: 0, y: 0, width: length, height: length))
        if let badge {
            let third = length / 3
            context.draw(badge, in: CGRect(x: length - third, y: 0, width: third, height: third))
        }
        return context.makeImage()
    }

    public static func writeICNS(guest pixels: Data, badge: CGImage?, to url: URL) throws {
        guard let guest = guestImage(pixels),
            let destination = CGImageDestinationCreateWithURL(
                url as CFURL, UTType.icns.identifier as CFString, sizes.count, nil)
        else { throw LauncherWriteError.noIcon }
        for side in sizes {
            guard let image = image(guest: guest, badge: badge, side: side) else { throw LauncherWriteError.noIcon }
            CGImageDestinationAddImage(destination, image, nil)
        }
        guard CGImageDestinationFinalize(destination) else { throw LauncherWriteError.noIcon }
    }
}
