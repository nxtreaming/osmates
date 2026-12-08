import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import OSMatesIntegrationSupport
import Testing

// Rows drawn at a 2880 x 1800 guest's sizes: a 72 x 32 switch, colours as macOS 27 draws them in light mode.
struct MacSwitchTests {
    typealias RGB = (UInt8, UInt8, UInt8)

    static let row: RGB = (246, 246, 246)
    static let grey: RGB = (221, 221, 221)
    static let accent: RGB = (0, 118, 247)
    static let white: RGB = (255, 255, 255)
    static let margin: RGB = (236, 236, 236)

    struct Canvas {
        let width = 1400
        let height = 600
        var rgba: [UInt8]

        init(_ colour: RGB) {
            rgba = [UInt8](repeating: 255, count: 1400 * 600 * 4)
            fill(0...1399, 0...599, colour)
        }

        mutating func fill(_ xs: ClosedRange<Int>, _ ys: ClosedRange<Int>, _ colour: RGB) {
            for y in ys {
                for x in xs {
                    let index = (y * width + x) * 4
                    (rgba[index], rgba[index + 1], rgba[index + 2]) = colour
                }
            }
        }

        // The knob is inset 3 pixels, at the track's left when off and its right when on.
        mutating func drawSwitch(left: Int, top: Int, on: Bool, knob: RGB = MacSwitchTests.white) {
            fill(left...left + 71, top...top + 31, on ? MacSwitchTests.accent : MacSwitchTests.grey)
            let knobLeft = on ? left + 29 : left + 3
            fill(knobLeft...knobLeft + 39, top + 3...top + 28, knob)
        }

        // Glyphs that touch through their anti-aliased edges, so a line reads as one stretch with no wide fill.
        mutating func drawText(_ xs: ClosedRange<Int>, top: Int) {
            let shades: [UInt8] = [150, 60, 60, 150, 200]
            for x in xs {
                let shade = shades[(x - xs.lowerBound) % shades.count]
                fill(x...x, top...top + 19, (shade, shade, shade))
            }
        }

        // The window's margin and edge, and behind it another window with a control the size of a switch.
        mutating func drawWindowEdge() {
            fill(1200...1239, 0...599, MacSwitchTests.margin)
            fill(1240...1240, 0...599, (150, 150, 150))
            fill(1300...1371, 198...229, MacSwitchTests.grey)
        }

        var pixels: ScreenPixels { ScreenPixels(width: width, height: height, rgba: rgba) }
    }

    static func title(_ text: String = "osmates in Terminal", y: Int) -> ScreenText {
        ScreenText(text: text, confidence: 1, x: 100, y: y, width: 260, height: 28)
    }

    static func isOnSwitch(_ point: DisplayPoint?, left: Int, top: Int) -> Bool {
        guard let point else { return false }
        return (left...left + 71).contains(point.x) && (top...top + 31).contains(point.y)
    }

    @Test func findsAnOffSwitchLevelWithItsTitle() {
        var canvas = Canvas(Self.row)
        canvas.drawText(100...360, top: 204)
        canvas.drawSwitch(left: 1100, top: 198, on: false)

        let point = MacSwitch.centre(inRowOf: Self.title(y: 200), in: canvas.pixels)

        #expect(Self.isOnSwitch(point, left: 1100, top: 198), "\(String(describing: point))")
    }

    @Test func findsAnOnSwitchBelowItsTitlesLine() {
        var canvas = Canvas(Self.row)
        canvas.drawText(100...360, top: 204)
        canvas.drawText(100...1000, top: 238)
        canvas.drawText(100...700, top: 272)
        canvas.drawSwitch(left: 1100, top: 236, on: true)

        let point = MacSwitch.centre(inRowOf: Self.title(y: 200), in: canvas.pixels)

        #expect(Self.isOnSwitch(point, left: 1100, top: 236), "\(String(describing: point))")
    }

    @Test func findsAnOffSwitchWhoseKnobIsTheRowsColour() {
        var canvas = Canvas(Self.white)
        canvas.drawText(100...360, top: 204)
        canvas.drawSwitch(left: 1100, top: 198, on: false, knob: Self.white)

        let point = MacSwitch.centre(inRowOf: Self.title(y: 200), in: canvas.pixels)

        #expect(Self.isOnSwitch(point, left: 1100, top: 198), "\(String(describing: point))")
    }

    @Test func takesItsOwnRowsSwitchNotTheOnesAboveAndBelowOrBeyondTheWindow() {
        var canvas = Canvas(Self.row)
        canvas.drawWindowEdge()
        canvas.drawSwitch(left: 1100, top: 158, on: true)
        canvas.fill(80...1199, 192...193, (230, 230, 230))
        canvas.drawText(100...360, top: 204)
        canvas.drawSwitch(left: 1100, top: 198, on: false)
        canvas.drawText(100...360, top: 274)
        canvas.drawSwitch(left: 1100, top: 268, on: true)

        let point = MacSwitch.centre(inRowOf: Self.title(y: 200), in: canvas.pixels)

        #expect(Self.isOnSwitch(point, left: 1100, top: 198), "\(String(describing: point))")
    }

    @Test func seesNoSwitchInARowWithout() {
        var canvas = Canvas(Self.row)
        canvas.drawText(100...360, top: 204)
        canvas.drawText(100...1150, top: 238)
        canvas.drawWindowEdge()

        #expect(MacSwitch.centre(inRowOf: Self.title(y: 200), in: canvas.pixels) == nil)
    }

    // As Vision read the rendered Command Line section on macOS 27 at twice the points.
    @Test func readsATitleVisionDroppedADotFrom() {
        let lines = [
            Self.title("Turn on Add ~/.local/bin to the PATH too, unless your shell already looks there.", y: 420),
            Self.title("Add ~/local/bin to the PATH", y: 496),
            Self.title("Makes ~/.zprofile with two lines. Turning this off removes the file.", y: 534),
        ]

        #expect(MacSwitch.row(named: "Add ~/.local/bin to the PATH", in: lines) == lines[1])
        #expect(MacSwitch.row(named: "osmates in Terminal", in: lines) == nil)
    }

    @Test func readsAPNGTopRowFirst() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: 4, height: 3, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 3))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 2, width: 4, height: 1))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))

        let pixels = try #require(ScreenPixels(png: data as Data))

        #expect(pixels.width == 4 && pixels.height == 3)
        #expect(Array(pixels.rgba[0..<4]) == [255, 0, 0, 255])
        #expect(Array(pixels.rgba[32..<36]) == [0, 0, 255, 255])
        #expect(ScreenPixels(png: Data("not a PNG".utf8)) == nil)
    }
}
