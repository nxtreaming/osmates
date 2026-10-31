import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain

// A screenshot as sRGB bytes, four to a pixel, the top row first.
public struct ScreenPixels: Sendable {
    public let width: Int
    public let height: Int
    public let rgba: [UInt8]

    public init(width: Int, height: Int, rgba: [UInt8]) {
        precondition(rgba.count == width * height * 4, "\(rgba.count) bytes for \(width) x \(height)")
        self.width = width
        self.height = height
        self.rgba = rgba
    }

    public init?(png: Data) {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let (width, height) = (image.width, image.height)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.init(width: width, height: height, rgba: rgba)
    }

    fileprivate func colour(_ x: Int, _ y: Int) -> Colour {
        let index = (y * width + x) * 4
        return Colour(red: Int(rgba[index]), green: Int(rgba[index + 1]), blue: Int(rgba[index + 2]))
    }

    fileprivate struct Colour {
        var red: Int
        var green: Int
        var blue: Int

        func distance(to other: Colour) -> Int {
            abs(red - other.red) + abs(green - other.green) + abs(blue - other.blue)
        }
    }
}

// The switch at the end of a settings row, on (the accent track) or off (the grey one), where a person clicks it.
// A row with a description can put the switch level with the title or between its lines.
public enum MacSwitch {
    // By letters and digits alone: Vision can drop a dot or add a space, as in 'Add ~/local/bin to the PATH'.
    public static func row(named title: String, in lines: [ScreenText]) -> ScreenText? {
        func letters(_ text: String) -> String {
            String(text.unicodeScalars.filter(CharacterSet.alphanumerics.contains))
        }
        let wanted = letters(title)
        return lines.first { letters($0.text) == wanted }
    }

    // The middle of the switch, or nil when the screenshot shows none near the row.
    public static func centre(inRowOf title: ScreenText, in pixels: ScreenPixels) -> DisplayPoint? {
        let line = max(title.height, 1)
        let start = title.x + title.width + 8
        let middle = title.y + line / 2
        guard start < pixels.width, (0..<pixels.height).contains(middle) else { return nil }
        let row = pixels.colour(start, middle)
        let band = max(0, title.y - line)...min(pixels.height - 1, title.y + 5 * line)
        let switches = shapes(in: band, from: start, unlike: row, in: pixels).filter { shape in
            let level = (shape.top + shape.bottom) / 2
            // The window's margin and the rows' separators run past a switch's size.
            let sized =
                (line / 2...3 * line).contains(shape.bottom - shape.top + 1) && shape.right - shape.left < 4 * line
            // Between the title and what lies beyond the window, the window's edge is in the way.
            let inSight =
                stretches(at: level, from: start, unlike: row, in: pixels).first?
                .overlaps(shape.left...shape.right) == true
            let onTheRow =
                shape.right + 8 < pixels.width && pixels.colour(shape.left - 8, level).distance(to: row) <= 12
                && pixels.colour(shape.right + 8, level).distance(to: row) <= 12
            // A shape that ends above the title's middle is the row above's.
            return sized && inSight && onTheRow && shape.bottom >= middle
        }
        guard let found = switches.min(by: { $0.top < $1.top }) else { return nil }
        return DisplayPoint(x: (found.left + found.right) / 2, y: (found.top + found.bottom) / 2)
    }

    private struct Shape {
        var top: Int
        var bottom: Int
        var left: Int
        var right: Int
    }

    // Stretches joined where they overlap on adjacent lines.
    private static func shapes(
        in band: ClosedRange<Int>, from start: Int, unlike row: ScreenPixels.Colour, in pixels: ScreenPixels
    ) -> [Shape] {
        var found: [(y: Int, span: ClosedRange<Int>)] = []
        var parent: [Int] = []
        func root(_ index: Int) -> Int {
            var index = index
            while parent[index] != index {
                parent[index] = parent[parent[index]]
                index = parent[index]
            }
            return index
        }
        var above: [Int] = []
        for y in band {
            var here: [Int] = []
            for span in stretches(at: y, from: start, unlike: row, in: pixels) {
                let index = found.count
                found.append((y, span))
                parent.append(index)
                for other in above where found[other].span.overlaps(span) {
                    parent[root(other)] = root(index)
                }
                here.append(index)
            }
            above = here
        }
        var shapes: [Int: Shape] = [:]
        for (index, piece) in found.enumerated() {
            let key = root(index)
            var shape =
                shapes[key]
                ?? Shape(top: piece.y, bottom: piece.y, left: piece.span.lowerBound, right: piece.span.upperBound)
            shape.top = min(shape.top, piece.y)
            shape.bottom = max(shape.bottom, piece.y)
            shape.left = min(shape.left, piece.span.lowerBound)
            shape.right = max(shape.right, piece.span.upperBound)
            shapes[key] = shape
        }
        return Array(shapes.values)
    }

    // Stretches of other colours than the row's that hold one fill wider than 20 pixels, as a switch's track or knob
    // does and a line of text does not: a fill changes by little from one pixel to the next, a glyph's edge by more.
    private static func stretches(at y: Int, from start: Int, unlike row: ScreenPixels.Colour, in pixels: ScreenPixels)
        -> [ClosedRange<Int>]
    {
        var stretches: [ClosedRange<Int>] = []
        var stretch: Int?
        var fill = start
        var widest = 0
        var previous = row
        for x in start...pixels.width {
            let pixel = x < pixels.width ? pixels.colour(x, y) : row
            if pixel.distance(to: row) <= 12 {
                if let first = stretch, max(widest, x - fill) > 20 {
                    stretches.append(first...(x - 1))
                }
                stretch = nil
            } else if stretch == nil {
                (stretch, fill, widest) = (x, x, 0)
            } else if pixel.distance(to: previous) > 12 {
                widest = max(widest, x - fill)
                fill = x
            }
            previous = pixel
        }
        return stretches
    }
}
