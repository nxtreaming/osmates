import Foundation

// The base block of a VESA E-EDID 1.4 for a display whose preferred mode is `width` by `height` at 60 Hz, with the
// timing of VESA CVT 1.2's reduced blanking, and the common modes a display of that kind also takes.
struct EDID {
    let width: Int
    let height: Int

    // An unregistered PNP ID, as the USB and PCI IDs are (ADR-0020).
    static let manufacturer = "OSM"
    static let name = "OSMates"

    // Standard timings (3.9): the modes besides the preferred one, at 60 Hz.
    static let standardModes: [(width: Int, height: Int)] = [
        (1280, 720), (1280, 800), (1440, 900), (1600, 900), (1680, 1050), (1920, 1080), (1920, 1200),
    ]

    var bytes: [UInt8] {
        var block: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        let letters = Self.manufacturer.utf8.map { UInt16($0 - 0x40) }
        let vendor = letters[0] << 10 | letters[1] << 5 | letters[2]
        block += [UInt8(vendor >> 8), UInt8(vendor & 0xFF)] + AML.bytes(UInt16(1)) + AML.bytes(UInt32(0))
        // Week 0 and the model year 2026, then version 1.4.
        block += [0, UInt8(2026 - 1990), 1, 4]
        // Digital input at 8 bits a primary colour; size unknown; gamma 2.2; sRGB, the preferred mode native.
        block += [0xA0, 0, 0, 120, 0x06]
        // sRGB's chromaticity.
        block += [0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54]
        // Established timings: 640x480, 800x600 and 1024x768 at 60 Hz.
        block += [0x21, 0x08, 0x00]
        for index in 0..<8 {
            guard index < Self.standardModes.count else {
                block += [0x01, 0x01]
                continue
            }
            let mode = Self.standardModes[index]
            block += [UInt8(mode.width / 8 - 31), Self.aspect(mode) << 6]
        }
        block += detailedTiming
        block += Self.descriptor(0xFC, Array(Self.name.utf8) + [0x0A])
        block += Self.descriptor(0x10, [])
        block += Self.descriptor(0x10, [])
        // No extension blocks, then the checksum.
        block.append(0)
        block.append(0 &- block.reduce(0, &+))
        return block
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

    // CVT reduced blanking: 160 pixels of horizontal blanking, at least 460 µs of vertical blanking, a 0.25 MHz
    // clock step, positive horizontal and negative vertical sync.
    var detailedTiming: [UInt8] {
        let verticalSync: Int
        switch width * 10 / height {
        case 13: verticalSync = 4
        case 17: verticalSync = 5
        case 16: verticalSync = 6
        case 12: verticalSync = 7
        default: verticalSync = 10
        }
        let linePeriod = (1_000_000.0 / 60 - 460) / Double(height)
        let blankingLines = max(Int((460 / linePeriod).rounded(.up)), 3 + verticalSync + 6)
        let totalPixels = width + 160
        let clock =
            (60 * Double(height + blankingLines) * Double(totalPixels) / 1_000_000 / 0.25).rounded(.down)
            * 0.25
        let clockUnits = UInt16(min(clock * 100, 65535))
        let horizontalBlank = 160
        let horizontalFront = 48
        let horizontalSync = 32
        let verticalFront = 3
        var timing = AML.bytes(clockUnits)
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
            0, 0, 0, 0, 0,
            // Digital separate sync, vertical negative, horizontal positive.
            0x1A,
        ]
        return timing
    }
}
