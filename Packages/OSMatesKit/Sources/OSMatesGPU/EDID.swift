import Foundation
import OSMatesDomain

// A VESA E-EDID 1.4 base block preferring `width` by `height` at CVT 1.2 reduced blanking, 60 Hz or else 30 Hz, and,
// when offered and a detailed timing holds it, a CTA-861 extension with the size at 120 Hz (ADR-0189). A size larger
// than a detailed timing holds, as a 5K display's, prefers its half; HDR adds CTA-861.3's HDR static metadata and the
// colorimetry data block to the extension (ADR-0206).
public struct EDID: Equatable, Sendable {
    // The image's size in millimetres (3.6.2, 3.10.2).
    public struct ImageSize: Equatable, Sendable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    // What the display is HDR10 to a guest, as CTA-861-G (7.5.13) codes it: a luminance of 50 x 2^(code / 32)
    // cd/m², and a minimum of the maximum x (code / 255)² / 100.
    public struct HighDynamicRange: Equatable, Sendable {
        public var maximumLuminance: UInt8
        public var maximumFrameAverageLuminance: UInt8
        public var minimumLuminance: UInt8

        public init(maximumLuminance: UInt8, maximumFrameAverageLuminance: UInt8, minimumLuminance: UInt8) {
            self.maximumLuminance = maximumLuminance
            self.maximumFrameAverageLuminance = maximumFrameAverageLuminance
            self.minimumLuminance = minimumLuminance
        }

        // About 993, 800 and 0.00015 cd/m²: a mastering range that the Mac's tone mapping brings into any screen's
        // headroom. The codes of 128 and more, and 1, are no VIC viogpudo 0.1.302 would list (ADR-0206).
        public static let standard = HighDynamicRange(
            maximumLuminance: 138, maximumFrameAverageLuminance: 128, minimumLuminance: 1)

        public var maximumNits: Double { Self.nits(maximumLuminance) }
        public var minimumNits: Double {
            maximumNits * (Double(minimumLuminance) / 255) * (Double(minimumLuminance) / 255) / 100
        }

        static func nits(_ code: UInt8) -> Double {
            50 * pow(2, Double(code) / 32)
        }
    }

    public let width: Int
    public let height: Int
    // The base block's preferred timing: the size, or its half where a detailed timing cannot hold the size.
    public let timingWidth: Int
    public let timingHeight: Int
    public let refreshRate: Int
    // The extension's rate, nil without one.
    public let highRefreshRate: Int?
    // Nil leaves the size unknown, and with it the density a guest could pick its scale from.
    public let imageSize: ImageSize?
    public let highDynamicRange: HighDynamicRange?
    // The serial number a port's monitor has, in the ID serial and a display product serial descriptor, so that the
    // guest tells its displays apart whatever connector it gives each (ADR-0226); nil for none.
    public let serial: UInt32?

    static let name = "OSMates"
    // A PNP ID, which the UEFI Forum no longer issues (ADR-0030), and its product (ADR-0057).
    public static let manufacturer = "OSM"
    public static let product: UInt16 = 0x0001
    // A detailed timing holds 12 bits of each side.
    public static let largestSide = 4095
    // A detailed timing's pixel clock is two bytes of 10 kHz.
    static let fastestClock = 655.35
    // The base block gives each side a byte of whole centimetres, which is 0 only for an unknown size.
    static let imageSides = 5...2554
    static let refreshRates = [60, 30]
    public static let offeredHighRefreshRate = 120

    // Standard timings (3.9): the modes besides the preferred one, at 60 Hz.
    static let standardModes: [(width: Int, height: Int)] = [
        (1280, 720), (1280, 800), (1440, 900), (1600, 900), (1680, 1050), (1920, 1080), (1920, 1200),
    ]
    // Established timings I and II (3.8): 640x480, 800x600 and 1024x768 at 60 Hz, by their bits.
    static let establishedModes: [(width: Int, height: Int, byte: Int, bit: UInt8)] = [
        (640, 480, 0, 0x20), (800, 600, 0, 0x01), (1024, 768, 1, 0x08),
    ]

    // Nil for a size outside the display rule, `limits`, one neither it nor its half fits a detailed timing, or an
    // image size the base block cannot hold. `offersHighRefresh` adds the 120 Hz timing where its clock fits.
    public init?(
        width: Int, height: Int, limits: DisplaySpec.Limits, imageSize: ImageSize? = nil,
        offersHighRefresh: Bool = false, highDynamicRange: HighDynamicRange? = nil, serial: UInt32? = nil
    ) {
        guard limits.contains(width: width, height: height) else { return nil }
        let timed = Self.preferredRate(width: width, height: height).map { (width, height, $0) }
        guard
            let (timingWidth, timingHeight, refreshRate) = timed
                ?? Self.preferredRate(width: width / 2, height: height / 2).map({ (width / 2, height / 2, $0) })
        else { return nil }
        if let imageSize {
            guard Self.imageSides.contains(imageSize.width), Self.imageSides.contains(imageSize.height) else {
                return nil
            }
        }
        self.width = width
        self.height = height
        self.timingWidth = timingWidth
        self.timingHeight = timingHeight
        self.refreshRate = refreshRate
        let high = Self.offeredHighRefreshRate
        highRefreshRate =
            offersHighRefresh && timed != nil
                && Self.timing(width: width, height: height, refreshRate: high).clock <= Self.fastestClock
            ? high : nil
        self.imageSize = imageSize
        self.highDynamicRange = highDynamicRange
        self.serial = serial
    }

    // 60 Hz, or else 30 Hz, where a detailed timing holds the size and the clock; nil where it holds neither.
    private static func preferredRate(width: Int, height: Int) -> Int? {
        guard (1...largestSide).contains(width), (1...largestSide).contains(height) else { return nil }
        return refreshRates.first { timing(width: width, height: height, refreshRate: $0).clock <= fastestClock }
    }

    public var bytes: [UInt8] {
        var block: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        let letters = Self.manufacturer.utf8.map { UInt16($0 - 0x40) }
        let vendor = letters[0] << 10 | letters[1] << 5 | letters[2]
        let serialBytes = (serial ?? 0).littleEndianBytes
        block += [UInt8(vendor >> 8), UInt8(vendor & 0xFF)] + Self.littleEndian(Self.product) + serialBytes
        // Week 0 and the model year 2026, then version 1.4.
        block += [0, UInt8(2026 - 1990), 1, 4]
        // Digital input at 8 bits a primary colour; the size to the nearest centimetre; gamma 2.2; sRGB; and the
        // preferred timing native only where it is the display's own size, not its half (3.6.4).
        let centimetres = imageSize.map { [UInt8(($0.width + 5) / 10), UInt8(($0.height + 5) / 10)] }
        let native: UInt8 = timingWidth == width && timingHeight == height ? 0x02 : 0
        block += [0xA0] + (centimetres ?? [0, 0]) + [120, 0x04 | native]
        // sRGB's chromaticity.
        block += [0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54]
        var established: [UInt8] = [0, 0, 0]
        for mode in Self.establishedModes where fits(mode) {
            established[mode.byte] |= mode.bit
        }
        block += established
        let standard = Self.standardModes.filter(fits)
        for index in 0..<8 {
            guard index < standard.count else {
                block += [0x01, 0x01]
                continue
            }
            let mode = standard[index]
            block += [UInt8(mode.width / 8 - 31), Self.aspect(mode) << 6]
        }
        block += detailedTiming(width: timingWidth, height: timingHeight, at: refreshRate)
        block += Self.descriptor(0xFC, Array(Self.name.utf8) + [0x0A])
        block += serial.map { Self.descriptor(0xFF, Array(String($0).utf8) + [0x0A]) } ?? Self.descriptor(0x10, [])
        block += Self.descriptor(0x10, [])
        let hasExtension = highRefreshRate != nil || highDynamicRange != nil
        block.append(hasExtension ? 1 : 0)
        block.append(Self.checksum(block))
        return hasExtension ? block + ctaExtension() : block
    }

    // A CTA-861 extension of version 3 (7.5): the data blocks HDR needs, then the size at 120 Hz where it fits; its
    // flags count the timings of the display's own size as native. viogpudo 0.1.302 reads every byte from 4 to d - 2
    // as a VIC, so without HDR the collection stays empty (ADR-0189), and with it the colorimetry block, whose last
    // byte is 0, comes last (ADR-0206).
    private func ctaExtension() -> [UInt8] {
        let blocks = highDynamicRange.map { Self.staticMetadataBlock($0) + Self.colorimetryBlock } ?? []
        let native = (timingWidth == width && timingHeight == height ? 1 : 0) + (highRefreshRate == nil ? 0 : 1)
        var block: [UInt8] = [0x02, 0x03, UInt8(4 + blocks.count), UInt8(native)] + blocks
        if let highRefreshRate {
            block += detailedTiming(width: width, height: height, at: highRefreshRate)
        }
        block += [UInt8](repeating: 0, count: 127 - block.count)
        block.append(Self.checksum(block))
        return block
    }

    // CTA-861.3's HDR static metadata data block, an extended block of tag 7 and code 06h (7.5.13): the EOTFs of SDR's
    // traditional gamma and SMPTE ST 2084, static metadata type 1, and the luminance a guest's content may have.
    static func staticMetadataBlock(_ range: HighDynamicRange) -> [UInt8] {
        [0xE6, 0x06, 0x05, 0x01, range.maximumLuminance, range.maximumFrameAverageLuminance, range.minimumLuminance]
    }

    // The colorimetry data block, of code 05h (7.5.5): BT.2020 RGB, the colour HDR10 sends.
    static let colorimetryBlock: [UInt8] = [0xE3, 0x05, 0x80, 0x00]

    private static func checksum(_ block: [UInt8]) -> UInt8 {
        0 &- block.reduce(0, &+)
    }

    // Modes no larger than the display.
    private func fits(_ mode: (width: Int, height: Int)) -> Bool {
        mode.width <= width && mode.height <= height
    }

    private func fits(_ mode: (width: Int, height: Int, byte: Int, bit: UInt8)) -> Bool {
        fits((mode.width, mode.height))
    }

    // 16:10, 4:3, 5:4 and 16:9, as standard timings code them.
    private static func aspect(_ mode: (width: Int, height: Int)) -> UInt8 {
        switch mode.width * 10 / mode.height {
        case 13: 1
        case 12: 2
        case 17: 3
        default: 0
        }
    }

    // A display descriptor (3.10.3): a tag and 13 bytes of data, padded with spaces after a line feed.
    private static func descriptor(_ tag: UInt8, _ data: [UInt8]) -> [UInt8] {
        let padding =
            tag == 0x10
            ? [UInt8](repeating: 0, count: 13 - data.count)
            : [UInt8](
                repeating: 0x20, count: 13 - data.count)
        return [0, 0, 0, tag, 0] + data + padding
    }

    // 160 pixels of horizontal blanking, 460 µs of vertical at least, 0.25 MHz clock steps, +hsync -vsync; in MHz.
    static func timing(width: Int, height: Int, refreshRate: Int)
        -> (clock: Double, blankingLines: Int, verticalSync: Int)
    {
        // CVT's sync lines by exact aspect ratio: 4:3, 16:9, 16:10, 5:4 and 15:9, and 10 for any other.
        let verticalSync =
            [(4, 3, 4), (16, 9, 5), (16, 10, 6), (5, 4, 7), (15, 9, 7)].first {
                height % $0.1 == 0 && height / $0.1 * $0.0 == width
            }?.2 ?? 10
        let rate = Double(refreshRate)
        let linePeriod = (1_000_000.0 / rate - 460) / Double(height)
        // VBI_LINES: whole lines of 460 µs and one more, even where 460 µs is a whole number of lines.
        let blankingLines = max(Int((460 / linePeriod).rounded(.down)) + 1, 3 + verticalSync + 6)
        let clock =
            (rate * Double(height + blankingLines) * Double(width + 160) / 1_000_000 / 0.25).rounded(.down) * 0.25
        return (clock, blankingLines, verticalSync)
    }

    func detailedTiming(width: Int, height: Int, at refreshRate: Int) -> [UInt8] {
        let (clock, blankingLines, verticalSync) = Self.timing(width: width, height: height, refreshRate: refreshRate)
        let horizontalBlank = 160
        let horizontalFront = 48
        let horizontalSync = 32
        let verticalFront = 3
        let image = imageSize ?? ImageSize(width: 0, height: 0)
        var timing = Self.littleEndian(UInt16((clock * 100).rounded()))
        timing += [
            UInt8(width & 0xFF), UInt8(horizontalBlank & 0xFF),
            UInt8((width >> 8) << 4 | horizontalBlank >> 8),
            UInt8(height & 0xFF), UInt8(blankingLines & 0xFF),
            UInt8((height >> 8) << 4 | blankingLines >> 8),
            UInt8(horizontalFront & 0xFF), UInt8(horizontalSync & 0xFF),
            UInt8((verticalFront & 0xF) << 4 | verticalSync & 0xF),
            UInt8(
                (horizontalFront >> 8) << 6 | (horizontalSync >> 8) << 4 | (verticalFront >> 4) << 2
                    | verticalSync >> 4),
            UInt8(image.width & 0xFF), UInt8(image.height & 0xFF), UInt8((image.width >> 8) << 4 | image.height >> 8),
            0, 0,
            // Digital separate sync, vertical negative, horizontal positive.
            0x1A,
        ]
        return timing
    }

    private static func littleEndian(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8(value >> 8)]
    }
}

extension UInt32 {
    fileprivate var littleEndianBytes: [UInt8] {
        [UInt8(self & 0xFF), UInt8(self >> 8 & 0xFF), UInt8(self >> 16 & 0xFF), UInt8(self >> 24)]
    }
}
