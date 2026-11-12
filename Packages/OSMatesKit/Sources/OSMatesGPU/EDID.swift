import Foundation
import OSMatesDomain

// A VESA E-EDID 1.4 base block preferring `width` by `height` at CVT 1.2 reduced blanking, 60 Hz or else 30 Hz, and,
// when offered and a detailed timing holds it, a CTA-861 extension with the size at 120 Hz (ADR-0189).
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

    public let width: Int
    public let height: Int
    public let refreshRate: Int
    // The extension's rate, nil without one.
    public let highRefreshRate: Int?
    // Nil leaves the size unknown, and with it the density a guest could pick its scale from.
    public let imageSize: ImageSize?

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

    // Nil for a size outside the engine's display rule, `limits`, one a detailed timing cannot hold, or an image size
    // the base block cannot. `offersHighRefresh` adds the 120 Hz timing where its clock fits.
    public init?(
        width: Int, height: Int, limits: DisplaySpec.Limits, imageSize: ImageSize? = nil,
        offersHighRefresh: Bool = false
    ) {
        guard limits.contains(width: width, height: height), width <= Self.largestSide, height <= Self.largestSide,
            let refreshRate = Self.refreshRates.first(where: {
                Self.timing(width: width, height: height, refreshRate: $0).clock <= Self.fastestClock
            })
        else { return nil }
        if let imageSize {
            guard Self.imageSides.contains(imageSize.width), Self.imageSides.contains(imageSize.height) else {
                return nil
            }
        }
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        let high = Self.offeredHighRefreshRate
        highRefreshRate =
            offersHighRefresh && Self.timing(width: width, height: height, refreshRate: high).clock <= Self.fastestClock
            ? high : nil
        self.imageSize = imageSize
    }

    public var bytes: [UInt8] {
        var block: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        let letters = Self.manufacturer.utf8.map { UInt16($0 - 0x40) }
        let vendor = letters[0] << 10 | letters[1] << 5 | letters[2]
        block += [UInt8(vendor >> 8), UInt8(vendor & 0xFF)] + Self.littleEndian(Self.product) + [0, 0, 0, 0]
        // Week 0 and the model year 2026, then version 1.4.
        block += [0, UInt8(2026 - 1990), 1, 4]
        // Digital input at 8 bits a primary colour; the size to the nearest centimetre; gamma 2.2; sRGB, native.
        let centimetres = imageSize.map { [UInt8(($0.width + 5) / 10), UInt8(($0.height + 5) / 10)] }
        block += [0xA0] + (centimetres ?? [0, 0]) + [120, 0x06]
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
        block += detailedTiming(at: refreshRate)
        block += Self.descriptor(0xFC, Array(Self.name.utf8) + [0x0A])
        block += Self.descriptor(0x10, [])
        block += Self.descriptor(0x10, [])
        block.append(highRefreshRate == nil ? 0 : 1)
        block.append(Self.checksum(block))
        return highRefreshRate.map { block + ctaExtension(at: $0) } ?? block
    }

    // A CTA-861 extension of version 3 (7.5) whose detailed timings start at byte 4, as it has no data blocks, and whose
    // flags count the E-EDID's two timings as native. viogpudo 0.1.302 reads every byte of the data block collection
    // as a VIC, so an empty one gives it no wrong modes (ADR-0189).
    private func ctaExtension(at refreshRate: Int) -> [UInt8] {
        var block: [UInt8] = [0x02, 0x03, 0x04, 0x02] + detailedTiming(at: refreshRate)
        block += [UInt8](repeating: 0, count: 127 - block.count)
        block.append(Self.checksum(block))
        return block
    }

    private static func checksum(_ block: [UInt8]) -> UInt8 {
        0 &- block.reduce(0, &+)
    }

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

    func detailedTiming(at refreshRate: Int) -> [UInt8] {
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
