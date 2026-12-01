#if DEBUG
    import Accelerate
    import CoreGraphics
    import Foundation
    import OSMatesDomain
    import OSMatesTesting
    import Synchronization
    import Testing

    @testable import OSMatesHypervisor

    // ADR-0202: what the Debug worker's app window spike measures and shows, on the host.

    // A guest window's crop of a 2880 x 1800 display, in an 800 x 600 point window.
    @Suite struct FramebufferCropTests {
        let crop = DisplayMapping.crop(DisplayRect(x: 412, y: 220, width: 1600, height: 1200))
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)

        @Test func aPointOfTheViewIsTheCropsPixel() {
            #expect(crop.pixel(at: CGPoint(x: 0, y: 600), in: bounds) == DisplayPoint(x: 412, y: 220))
            #expect(crop.pixel(at: CGPoint(x: 799.5, y: 0.5), in: bounds) == DisplayPoint(x: 2011, y: 1419))
            #expect(crop.pixel(at: CGPoint(x: 400, y: 300), in: bounds) == DisplayPoint(x: 1212, y: 820))
            #expect(crop.pixel(at: CGPoint(x: -1, y: 300), in: bounds) == nil)
            #expect(crop.pixel(at: CGPoint(x: 400, y: 601), in: bounds) == nil)
            #expect(crop.pixelsPerPoint(in: bounds) == 2)
        }

        @Test func theNearestPixelStaysInTheCrop() {
            #expect(crop.nearestPixel(at: CGPoint(x: -50, y: 700), in: bounds) == DisplayPoint(x: 412, y: 220))
            #expect(crop.nearestPixel(at: CGPoint(x: 900, y: -20), in: bounds) == DisplayPoint(x: 2011, y: 1419))
        }

        @Test func aPixelIsThePointAtItsMiddleAndBack() throws {
            for pixel in [DisplayPoint(x: 412, y: 220), DisplayPoint(x: 1000, y: 700), DisplayPoint(x: 2011, y: 1419)] {
                let point = try #require(crop.point(of: pixel, in: bounds))
                #expect(crop.pixel(at: point, in: bounds) == pixel)
            }
            #expect(crop.point(of: DisplayPoint(x: 412, y: 220), in: bounds) == CGPoint(x: 0.25, y: 599.75))
            #expect(crop.point(of: DisplayPoint(x: 0, y: 0), in: bounds) == CGPoint(x: 0.25, y: 599.75))
        }

        // CALayer's contents space has y up from the image's bottom in a layer that is not flipped.
        @Test func theContentsRectIsTheCropOverTheDisplay() {
            let rect = crop.contentsRect(width: 2880, height: 1800)
            #expect(rect.minX == 412.0 / 2880)
            #expect(rect.minY == (1800.0 - 1420) / 1800)
            #expect(rect.width == 1600.0 / 2880)
            #expect(rect.height == 1200.0 / 1800)
            #expect(
                DisplayMapping.whole(width: 2880, height: 1800).contentsRect(width: 2880, height: 1800)
                    == CGRect(x: 0, y: 0, width: 1, height: 1))
        }

        // The whole display keeps the machine window's letterbox.
        @Test func theWholeDisplayIsTheMachineWindows() {
            let whole = DisplayMapping.whole(width: 1600, height: 1000)
            let bounds = CGRect(x: 0, y: 0, width: 800, height: 800)
            #expect(whole.frame(in: bounds) == FramebufferView.frame(of: 1600, 1000, in: bounds))
            for point in [CGPoint(x: 10, y: 400), CGPoint(x: 799, y: 151), CGPoint(x: 400, y: 100)] {
                #expect(
                    whole.pixel(at: point, in: bounds)
                        == FramebufferView.pixel(at: point, in: bounds, width: 1600, height: 1000))
            }
            #expect(whole.shown == DisplayRect(x: 0, y: 0, width: 1600, height: 1000))
        }
    }

    // A BGRA image of `pixels` across one row.
    private func image(_ pixels: [(red: UInt8, green: UInt8, blue: UInt8)], height: Int = 1) -> CGImage? {
        var bytes: [UInt8] = []
        for _ in 0..<height {
            for pixel in pixels {
                bytes += [pixel.blue, pixel.green, pixel.red, 0xFF]
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
            let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: pixels.count, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pixels.count * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // Drawn again, as vImage keeps whatever layout suits Core Graphics and the data provider gives that.
    private func bytes(of image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xEE, count: image.width * image.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? bytes : []
    }

    @Suite struct KeyColourTests {
        @Test func onlyTheKeyGoes() throws {
            let colours: [(red: UInt8, green: UInt8, blue: UInt8)] = [
                (255, 0, 255), (254, 0, 255), (255, 1, 255), (255, 0, 254), (0, 0, 0), (255, 255, 255), (12, 34, 56),
            ]
            let source = try #require(image(colours))

            let keyed = try #require(KeyColour().key(source))

            let pixels = bytes(of: keyed)
            #expect(pixels.count == colours.count * 4)
            #expect(Array(pixels[0..<4]) == [0, 0, 0, 0], "magenta is clear")
            for (index, colour) in colours.enumerated().dropFirst() {
                let pixel = Array(pixels[index * 4..<index * 4 + 4])
                #expect(pixel == [colour.blue, colour.green, colour.red, 255], "\(colour) stays opaque and unchanged")
            }
        }

        // One buffer serves frame after frame while the size stays, and a new one a new size.
        @Test func keysFramesOfAnySize() throws {
            let keyer = KeyColour()
            let small = try #require(image([(255, 0, 255), (1, 2, 3)]))
            let large = try #require(image([(1, 2, 3), (255, 0, 255), (255, 0, 255)], height: 2))

            let first = try #require(keyer.key(small))
            let second = try #require(keyer.key(large))
            let third = try #require(keyer.key(small))

            #expect(bytes(of: first) == [0, 0, 0, 0, 3, 2, 1, 255])
            #expect(bytes(of: second) == [3, 2, 1, 255, 0, 0, 0, 0, 0, 0, 0, 0, 3, 2, 1, 255, 0, 0, 0, 0, 0, 0, 0, 0])
            #expect(bytes(of: third) == bytes(of: first))
        }
    }

    // A capture of a window 2 x 1 points at scale 2: of its 4 x 2 pixels, only the top row's right half is opaque.
    @Suite struct WindowPixelTests {
        let size = CGSize(width: 2, height: 1)

        // The pixel's four bytes in memory for an opaque pixel and a clear one, in the layout the bitmap info names.
        func capture(_ alpha: CGImageAlphaInfo, _ order: CGImageByteOrderInfo, opaque: [UInt8], clear: [UInt8])
            -> CGImage?
        {
            var bytes: [UInt8] = []
            for y in 0..<2 {
                for x in 0..<4 {
                    bytes += y == 0 && x >= 2 ? opaque : clear
                }
            }
            guard let provider = CGDataProvider(data: Data(bytes) as CFData),
                let space = CGColorSpace(name: CGColorSpace.sRGB)
            else { return nil }
            return CGImage(
                width: 4, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 16, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue | order.rawValue), provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent)
        }

        // ScreenCaptureKit's BGRA first, then the other layouts of 8-bit samples with alpha.
        @Test func readsTheAlphaUnderAPointOfTheWindow() throws {
            let layouts: [(CGImageAlphaInfo, CGImageByteOrderInfo, opaque: [UInt8])] = [
                (.premultipliedFirst, .order32Little, [30, 20, 10, 255]),
                (.premultipliedFirst, .orderDefault, [255, 10, 20, 30]),
                (.premultipliedLast, .order32Little, [255, 30, 20, 10]),
                (.premultipliedLast, .order32Big, [10, 20, 30, 255]),
                (.first, .order32Big, [255, 10, 20, 30]),
            ]
            for (alpha, order, opaque) in layouts {
                let image = try #require(capture(alpha, order, opaque: opaque, clear: [0, 0, 0, 0]))
                let read = { (x: CGFloat, y: CGFloat) in
                    WindowPixel.alpha(of: image, at: CGPoint(x: x, y: y), inWindowOf: size)
                }

                #expect(read(1.5, 0.75) == 255, "\(alpha) \(order): the top right is opaque")
                #expect(read(0.5, 0.75) == 0, "\(alpha) \(order): the top left is clear")
                #expect(read(1.5, 0.25) == 0, "\(alpha) \(order): y goes up from the bottom")
                #expect(read(0, 1) == 0)
                #expect(read(2, 0.5) == nil && read(-0.1, 0.5) == nil && read(1, 0) == nil, "off the window")
            }
        }

        @Test func anImageWithoutAlphaIsOpaque() throws {
            let image = try #require(
                capture(.noneSkipFirst, .order32Little, opaque: [30, 20, 10, 0], clear: [0, 0, 0, 0]))

            #expect(WindowPixel.alpha(of: image, at: CGPoint(x: 0.5, y: 0.25), inWindowOf: size) == 255)
        }
    }

    @Suite struct FrameDifferenceTests {
        let white: (red: UInt8, green: UInt8, blue: UInt8) = (255, 255, 255)
        let black: (red: UInt8, green: UInt8, blue: UInt8) = (0, 0, 0)

        func frame(width: Int = 40, height: Int = 20, black area: DisplayRect? = nil) -> CGImage? {
            var bytes: [UInt8] = []
            for y in 0..<height {
                for x in 0..<width {
                    let isBlack = area?.contains(DisplayPoint(x: x, y: y)) ?? false
                    bytes += isBlack ? [0, 0, 0, 255] : [255, 255, 255, 255]
                }
            }
            guard let provider = CGDataProvider(data: Data(bytes) as CFData),
                let space = CGColorSpace(name: CGColorSpace.sRGB)
            else { return nil }
            return CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }

        @Test func boxesWhatChangedInTheRegion() throws {
            let before = try #require(frame())
            let typed = try #require(frame(black: DisplayRect(x: 21, y: 3, width: 17, height: 9)))
            let everything = DisplayRect(x: 0, y: 0, width: 40, height: 20)

            #expect(FrameDifference.box(between: before, and: before, in: everything) == nil)
            #expect(
                FrameDifference.box(between: before, and: typed, in: everything)
                    == DisplayRect(x: 21, y: 3, width: 17, height: 9))
            #expect(
                FrameDifference.box(between: before, and: typed, in: DisplayRect(x: 0, y: 5, width: 25, height: 2))
                    == DisplayRect(x: 21, y: 5, width: 4, height: 2))
            #expect(
                FrameDifference.box(between: before, and: typed, in: DisplayRect(x: 0, y: 0, width: 20, height: 20))
                    == nil)
        }

        // A caret's blink is a narrow change, which the latency does not take for a response.
        @Test func aBlinkIsNarrow() throws {
            let before = try #require(frame())
            let blink = try #require(frame(black: DisplayRect(x: 30, y: 2, width: 4, height: 16)))
            let box = try #require(
                FrameDifference.box(between: before, and: blink, in: DisplayRect(x: 0, y: 0, width: 40, height: 20)))
            #expect(box.width < InputLatency<ManualClock>.minimumWidth)
        }

        // Images of other sizes cannot be compared, which counts as a change of the whole region.
        @Test func imagesOfAnotherSizeChangedAll() throws {
            let before = try #require(frame())
            let after = try #require(frame(width: 30))
            let region = DisplayRect(x: 0, y: 0, width: 50, height: 10)
            #expect(
                FrameDifference.box(between: before, and: after, in: region)
                    == DisplayRect(x: 0, y: 0, width: 30, height: 10))
            #expect(
                FrameDifference.box(between: before, and: after, in: DisplayRect(x: 60, y: 0, width: 5, height: 5))
                    == nil)
        }
    }

    @Suite(.timeLimit(.minutes(1))) struct InputLatencyTests {
        let clock = ManualClock()

        @Test func timesAnInputToTheFirstWideChange() {
            var latency = InputLatency(clock: clock)
            latency.input("a", in: "app")
            clock.advance(by: .milliseconds(5))
            #expect(latency.shown(changeWidth: nil, at: clock.now) == nil, "an unchanged frame")
            #expect(latency.shown(changeWidth: 4, at: clock.now) == nil, "a blink")
            clock.advance(by: .milliseconds(20))

            let sample = latency.shown(changeWidth: 20, at: clock.now.advanced(by: .milliseconds(8)))

            #expect(sample == .init(trial: "app", input: "a", latency: .milliseconds(33)))
            #expect(latency.blinks == 1)
            #expect(!latency.isWaiting)
            #expect(latency.shown(changeWidth: 40, at: clock.now) == nil, "a later frame answers no input")
        }

        @Test func anInputWithoutAFrameIsMissed() {
            var latency = InputLatency(clock: clock, limit: .seconds(1))
            latency.input("a", in: "minimised")
            clock.advance(by: .milliseconds(900))
            #expect(latency.expire() == nil)
            clock.advance(by: .milliseconds(200))
            #expect(latency.expire() == .init(trial: "minimised", input: "a", latency: nil))
            latency.input("b", in: "minimised")
            latency.input("c", in: "minimised")
            clock.advance(by: .seconds(2))
            #expect(
                latency.shown(changeWidth: 30, at: clock.now) == .init(trial: "minimised", input: "c", latency: nil))
            #expect(latency.summaries.map(\.missed) == [3])
        }

        @Test func summarisesEachTrialInItsOrder() {
            var latency = InputLatency(clock: clock)
            for (trial, milliseconds) in [("machine", 10), ("app", 30), ("machine", 20), ("app", 50), ("machine", 30)] {
                latency.input("x", in: trial)
                clock.advance(by: .milliseconds(milliseconds))
                latency.shown(changeWidth: 10, at: clock.now)
            }
            latency.input("y", in: "app")
            clock.advance(by: .seconds(3))
            latency.expire()

            let summaries = latency.summaries

            #expect(summaries.map(\.trial) == ["machine", "app"])
            #expect(summaries[0].count == 3 && summaries[0].missed == 0)
            #expect(summaries[0].median == .milliseconds(20) && summaries[0].p95 == .milliseconds(30))
            #expect(summaries[1].count == 2 && summaries[1].missed == 1)
            #expect(summaries[1].median == .milliseconds(30) && summaries[1].maximum == .milliseconds(50))
            let report = latency.report.split(separator: "\n")
            #expect(report.count == 4)
            #expect(report[1].hasPrefix("machine") && report[1].hasSuffix("30.0"))
            #expect(report[2].hasPrefix("app") && report[2].contains("     1"))
        }

        @Test func percentilesAreTheNearestRank() {
            let times = (1...20).map { Duration.milliseconds($0) }
            #expect(InputLatency<ManualClock>.percentile(50, of: times) == .milliseconds(10))
            #expect(InputLatency<ManualClock>.percentile(95, of: times) == .milliseconds(19))
            #expect(InputLatency<ManualClock>.percentile(95, of: [.milliseconds(7)]) == .milliseconds(7))
            #expect(InputLatency<ManualClock>.percentile(50, of: []) == nil)
            #expect(InputLatency<ManualClock>.milliseconds(.microseconds(12_345)) == "12.3")
        }
    }

    // Each view of the display wakes once per frame it has not taken, and they share one image a frame.
    extension MachineDisplayTests {
        @Test func twoObserversEachWakeOnce() {
            let wakes = Mutex((window: 0, app: 0))
            display.onChange { wakes.withLock { $0.window += 1 } }
            let app = display.addCompanion { wakes.withLock { $0.app += 1 } }

            display.changed()
            display.changed()
            #expect(wakes.withLock { $0 } == (1, 1))
            #expect(display.takeWake(of: app))
            #expect(!display.takeWake(of: app))
            display.changed()
            #expect(wakes.withLock { $0 } == (1, 2), "the window's view has not taken its wake")
            #expect(display.takeWake())

            display.removeCompanion(app)
            display.changed()
            #expect(wakes.withLock { $0 } == (2, 2))
            #expect(!display.takeWake(of: app))
        }

        @Test func sharesOneImagePerFrame() {
            present()
            let images = gpu.images.withLock { $0 }
            let app = display.addCompanion {}

            let frame = display.frame
            let first = display.image(of: frame)
            let second = display.image(of: frame)
            #expect(first != nil && first === second)
            #expect(gpu.images.withLock { $0 } - images == 1)
            present()
            let next = display.image(of: display.frame)
            #expect(next !== first)
            #expect(gpu.images.withLock { $0 } - images == 2)

            display.removeCompanion(app)
            _ = display.image(of: display.frame)
            _ = display.image(of: display.frame)
            #expect(gpu.images.withLock { $0 } - images == 4, "the window's view alone makes its own")
        }
    }
#endif
