#if DEBUG
    import CoreGraphics
    import Foundation
    import OSMatesDomain

    // The box around what changed between two display images, for the app window spike (ADR-0202 point 8).
    public enum FrameDifference {
        // Nil when nothing in `rect` differs; the whole rectangle when the images cannot be compared.
        public static func box(between before: CGImage, and after: CGImage, in rect: DisplayRect) -> DisplayRect? {
            let rect = clipped(rect, width: min(before.width, after.width), height: min(before.height, after.height))
            guard let rect else { return nil }
            guard before.width == after.width, before.height == after.height, before.bitsPerPixel == 32,
                after.bitsPerPixel == 32, before.bitmapInfo == after.bitmapInfo,
                let first = before.dataProvider?.data, let second = after.dataProvider?.data,
                let one = CFDataGetBytePtr(first), let other = CFDataGetBytePtr(second),
                CFDataGetLength(first) >= before.bytesPerRow * before.height,
                CFDataGetLength(second) >= after.bytesPerRow * after.height
            else { return rect }
            var box: (left: Int, top: Int, right: Int, bottom: Int)?
            let width = rect.width * 4
            for y in rect.y..<rect.maxY {
                let a = one + y * before.bytesPerRow + rect.x * 4
                let b = other + y * after.bytesPerRow + rect.x * 4
                guard memcmp(a, b, width) != 0 else { continue }
                let left = rect.x + firstDifference(a, b, pixels: rect.width)
                let right = rect.x + lastDifference(a, b, pixels: rect.width) + 1
                box = (
                    min(box?.left ?? left, left), box?.top ?? y, max(box?.right ?? right, right), y + 1
                )
            }
            return box.map { DisplayRect(x: $0.left, y: $0.top, width: $0.right - $0.left, height: $0.bottom - $0.top) }
        }

        private static let block = 16

        private static func firstDifference(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>, pixels: Int) -> Int {
            var start = 0
            while start + block < pixels, memcmp(a + start * 4, b + start * 4, block * 4) == 0 {
                start += block
            }
            for pixel in start..<pixels where memcmp(a + pixel * 4, b + pixel * 4, 4) != 0 {
                return pixel
            }
            return pixels - 1
        }

        private static func lastDifference(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>, pixels: Int) -> Int {
            var end = pixels
            while end - block > 0, memcmp(a + (end - block) * 4, b + (end - block) * 4, block * 4) == 0 {
                end -= block
            }
            for pixel in stride(from: end - 1, through: 0, by: -1) where memcmp(a + pixel * 4, b + pixel * 4, 4) != 0 {
                return pixel
            }
            return 0
        }

        private static func clipped(_ rect: DisplayRect, width: Int, height: Int) -> DisplayRect? {
            let left = max(rect.x, 0)
            let top = max(rect.y, 0)
            let right = min(rect.maxX, width)
            let bottom = min(rect.maxY, height)
            guard right > left, bottom > top else { return nil }
            return DisplayRect(x: left, y: top, width: right - left, height: bottom - top)
        }
    }
#endif
