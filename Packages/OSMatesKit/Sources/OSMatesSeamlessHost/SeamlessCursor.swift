import AppKit
import OSMatesSeamlessWire

// The Mac's pointer wears the guest's cursor over a seamless window, as over the machine window (ADR-0226); none hides
// it, as when the guest draws its own.
@MainActor
enum SeamlessCursor {
    static let hidden = NSCursor(
        image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)

    static func cursor(of cursor: WireCursor?) -> NSCursor {
        guard let cursor, let image = image(of: cursor) else { return hidden }
        let ratio = cursor.pointsWide / Double(cursor.width)
        return NSCursor(
            image: NSImage(
                cgImage: image, size: NSSize(width: cursor.pointsWide, height: Double(cursor.height) * ratio)),
            hotSpot: NSPoint(x: Double(cursor.hotX) * ratio, y: Double(cursor.hotY) * ratio))
    }

    // B8G8R8A8 rows from the top, premultiplied, as the wire carries them.
    nonisolated static func image(of cursor: WireCursor) -> CGImage? {
        guard (try? cursor.validate()) != nil, let provider = CGDataProvider(data: cursor.pixels as CFData) else {
            return nil
        }
        return CGImage(
            width: cursor.width, height: cursor.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: cursor.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
