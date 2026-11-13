import Foundation

// Reads an E-EDID back by VESA E-EDID 1.4 (sections 3.1 to 3.11) and CTA-861-G (7.5), sharing no code with `EDID`, and
// throws on what either standard does not allow.
struct DecodedEDID {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    // A detailed timing descriptor (3.10.2, Table 3.21); sizes in pixels and lines, the image in millimetres.
    struct Timing: Equatable {
        var pixelClock: Int
        var width: Int
        var horizontalBlanking: Int
        var height: Int
        var verticalBlanking: Int
        var horizontalFrontPorch: Int
        var horizontalSync: Int
        var verticalFrontPorch: Int
        var verticalSync: Int
        var imageWidth: Int
        var imageHeight: Int
        var horizontalBorder: Int
        var verticalBorder: Int
        var flags: UInt8

        // In 10 kHz units, as the descriptor holds it.
        var refreshRate: Double {
            Double(pixelClock) * 10_000 / Double((width + horizontalBlanking) * (height + verticalBlanking))
        }

        var isInterlaced: Bool { flags & 0x80 != 0 }
        // Digital separate sync (bits 4 and 3), with each polarity.
        var isDigitalSeparateSync: Bool { flags & 0x18 == 0x18 }
        var verticalSyncIsPositive: Bool { flags & 0x04 != 0 }
        var horizontalSyncIsPositive: Bool { flags & 0x02 != 0 }

        // Microseconds of vertical blanking, which CVT keeps at 460 at least.
        var verticalBlankingTime: Double {
            Double(verticalBlanking * (width + horizontalBlanking)) / (Double(pixelClock) / 100)
        }
    }

    enum Descriptor: Equatable {
        case timing(Timing)
        case display(tag: UInt8, data: [UInt8])
    }

    struct StandardTiming: Equatable {
        var width: Int
        var height: Int
        var refreshRate: Int
    }

    // A CTA-861 extension of version 3.
    struct CTAExtension {
        var revision: Int
        // d, 0 for an extension without timings or data blocks.
        var detailedTimingsOffset: Int
        var underscan: Bool
        var basicAudio: Bool
        var ycbcr444: Bool
        var ycbcr422: Bool
        var nativeTimings: Int
        var dataBlocks: [(tag: Int, payload: [UInt8])]
        var timings: [Timing]

        // The short video descriptors of every video data block (7.5.1), with their native flag.
        var videoCodes: [(code: Int, isNative: Bool)] {
            dataBlocks.filter { $0.tag == 2 }.flatMap { block in
                block.payload.map { svd in (129...192).contains(svd) ? (Int(svd & 0x7F), true) : (Int(svd), false) }
            }
        }

        // The blocks of tag 7, each by its extended tag code, the payload's first byte (7.5).
        var extendedBlocks: [(code: Int, payload: [UInt8])] {
            dataBlocks.filter { $0.tag == 7 && !$0.payload.isEmpty }.map {
                (Int($0.payload[0]), Array($0.payload[1...]))
            }
        }

        // The colorimetry data block, extended tag code 05h (7.5.5): byte 3 flags the colorimetries, BT.2020 RGB at
        // bit 7; byte 4 has DCI-P3 at bit 7, bits 4 to 6 reserved, and the metadata profiles MD3 to MD0 at bits 3 to 0.
        struct Colorimetry {
            var colorimetries: UInt8
            var dciP3: Bool
            var metadataProfiles: UInt8

            var rgb2020: Bool { colorimetries & 0x80 != 0 }
        }

        func colorimetry() throws -> Colorimetry? {
            guard let block = extendedBlocks.first(where: { $0.code == 0x05 }) else { return nil }
            guard block.payload.count == 2 else {
                throw Failure(description: "a colorimetry block of \(block.payload)")
            }
            guard block.payload[1] & 0x70 == 0 else {
                throw Failure(description: "colorimetry's reserved bits are set")
            }
            return Colorimetry(
                colorimetries: block.payload[0], dciP3: block.payload[1] & 0x80 != 0,
                metadataProfiles: block.payload[1] & 0x0F)
        }

        // CTA-861.3's HDR static metadata data block, extended tag code 06h: the EOTFs, the static metadata types, and
        // up to three luminance codes, a maximum and a frame average of 50 x 2^(code / 32) cd/m² and a minimum of the
        // maximum x (code / 255)² / 100.
        struct StaticMetadata {
            var traditionalSDR: Bool
            var traditionalHDR: Bool
            var smpteST2084: Bool
            var hybridLogGamma: Bool
            var type1: Bool
            var maximumLuminance: Double?
            var maximumFrameAverageLuminance: Double?
            var minimumLuminance: Double?
        }

        func staticMetadata() throws -> StaticMetadata? {
            guard let block = extendedBlocks.first(where: { $0.code == 0x06 }) else { return nil }
            let payload = block.payload
            guard (2...5).contains(payload.count) else { throw Failure(description: "HDR metadata of \(payload)") }
            guard payload[0] & 0xF0 == 0, payload[1] & 0xFE == 0 else {
                throw Failure(description: "HDR metadata's reserved bits are set")
            }
            func luminance(_ index: Int) -> Double? {
                guard index < payload.count, payload[index] != 0 else { return nil }
                return 50 * pow(2, Double(payload[index]) / 32)
            }
            let maximum = luminance(2)
            var minimum: Double?
            if payload.count > 4 {
                guard let maximum else { throw Failure(description: "a minimum luminance without a maximum") }
                minimum = maximum * pow(Double(payload[4]) / 255, 2) / 100
            }
            return StaticMetadata(
                traditionalSDR: payload[0] & 0x01 != 0, traditionalHDR: payload[0] & 0x02 != 0,
                smpteST2084: payload[0] & 0x04 != 0, hybridLogGamma: payload[0] & 0x08 != 0,
                type1: payload[1] & 0x01 != 0,
                maximumLuminance: maximum, maximumFrameAverageLuminance: luminance(3), minimumLuminance: minimum)
        }
    }

    var manufacturer: String
    var product: Int
    var version: Int
    var revision: Int
    var isDigital: Bool
    var bitsPerColor: Int?
    var imageSizeInCentimetres: (width: Int, height: Int)
    var features: UInt8
    // Feature support bit 1 (3.6.4): the preferred timing has the native pixel format and refresh rate.
    var preferredTimingIsNative: Bool { features & 0x02 != 0 }
    var established: Set<String>
    var standard: [StandardTiming]
    var descriptors: [Descriptor]
    var extensions: [CTAExtension]

    var preferred: Timing? {
        guard case .timing(let timing) = descriptors.first else { return nil }
        return timing
    }

    var timings: [Timing] {
        descriptors.compactMap { descriptor -> Timing? in
            guard case .timing(let timing) = descriptor else { return nil }
            return timing
        } + extensions.flatMap(\.timings)
    }

    init(_ bytes: [UInt8]) throws {
        guard bytes.count >= 128, bytes.count % 128 == 0 else { throw Failure(description: "\(bytes.count) bytes") }
        guard Array(bytes[0..<8]) == [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00] else {
            throw Failure(description: "no header")
        }
        let extensionCount = Int(bytes[126])
        guard bytes.count == 128 * (1 + extensionCount) else {
            throw Failure(description: "\(extensionCount) extensions in \(bytes.count) bytes")
        }
        for block in 0...extensionCount {
            guard bytes[(block * 128)..<(block * 128 + 128)].reduce(0, &+) == 0 else {
                throw Failure(description: "block \(block) has a wrong checksum")
            }
        }
        let vendor = Int(bytes[8]) << 8 | Int(bytes[9])
        guard vendor & 0x8000 == 0 else { throw Failure(description: "the manufacturer's reserved bit is set") }
        let letters = [vendor >> 10 & 0x1F, vendor >> 5 & 0x1F, vendor & 0x1F]
        guard letters.allSatisfy({ (1...26).contains($0) }) else { throw Failure(description: "no PNP letters") }
        manufacturer = String(letters.map { Character(UnicodeScalar(UInt8($0 + 64))) })
        product = Int(bytes[10]) | Int(bytes[11]) << 8
        version = Int(bytes[18])
        revision = Int(bytes[19])
        guard version == 1, revision == 4 else { throw Failure(description: "version \(version).\(revision)") }
        isDigital = bytes[20] & 0x80 != 0
        let depth = Int(bytes[20] >> 4 & 0x07)
        bitsPerColor = isDigital && (1...6).contains(depth) ? 4 + 2 * depth : nil
        imageSizeInCentimetres = (Int(bytes[21]), Int(bytes[22]))
        features = bytes[24]
        established = Self.established(bytes[35], bytes[36], bytes[37])
        standard = try (0..<8).compactMap { try Self.standard(bytes[38 + 2 * $0], bytes[39 + 2 * $0]) }
        descriptors = try (0..<4).map { try Self.descriptor(Array(bytes[(54 + 18 * $0)..<(72 + 18 * $0)])) }
        extensions = try (0..<extensionCount).map {
            try Self.extensionBlock(Array(bytes[(128 * $0 + 128)..<(128 * $0 + 256)]))
        }
        guard preferred != nil else { throw Failure(description: "E-EDID 1.4 puts the preferred timing first") }
        let nativeTotal = extensions.map(\.nativeTimings).max() ?? 0
        guard nativeTotal <= timings.count else {
            throw Failure(description: "\(nativeTotal) native timings of \(timings.count)")
        }
    }

    // Established timings I and II (3.8, Table 3.18), as "width x height at refresh".
    private static func established(_ first: UInt8, _ second: UInt8, _ third: UInt8) -> Set<String> {
        let modes: [(byte: Int, bit: UInt8, name: String)] = [
            (0, 0x80, "720x400@70"), (0, 0x40, "720x400@88"), (0, 0x20, "640x480@60"), (0, 0x10, "640x480@67"),
            (0, 0x08, "640x480@72"), (0, 0x04, "640x480@75"), (0, 0x02, "800x600@56"), (0, 0x01, "800x600@60"),
            (1, 0x80, "800x600@72"), (1, 0x40, "800x600@75"), (1, 0x20, "832x624@75"), (1, 0x10, "1024x768@87i"),
            (1, 0x08, "1024x768@60"), (1, 0x04, "1024x768@70"), (1, 0x02, "1024x768@75"), (1, 0x01, "1280x1024@75"),
            (2, 0x80, "1152x870@75"),
        ]
        let bytes = [first, second, third]
        return Set(modes.filter { bytes[$0.byte] & $0.bit != 0 }.map(\.name))
    }

    // A standard timing (3.9, Table 3.19); 01 01 is an unused one.
    private static func standard(_ first: UInt8, _ second: UInt8) throws -> StandardTiming? {
        if first == 0x01, second == 0x01 { return nil }
        guard first != 0 else { throw Failure(description: "a standard timing of width 0") }
        let width = (Int(first) + 31) * 8
        let height =
            switch second >> 6 {
            case 0: width * 10 / 16
            case 1: width * 3 / 4
            case 2: width * 4 / 5
            default: width * 9 / 16
            }
        return StandardTiming(width: width, height: height, refreshRate: Int(second & 0x3F) + 60)
    }

    private static func descriptor(_ bytes: [UInt8]) throws -> Descriptor {
        guard bytes[0] == 0, bytes[1] == 0 else { return .timing(timing(bytes)) }
        guard bytes[2] == 0 else { throw Failure(description: "a display descriptor's byte 2 is \(bytes[2])") }
        let tag = bytes[3]
        let data = Array(bytes[5..<18])
        switch tag {
        case 0xFC, 0xFE, 0xFF:
            // Text: up to 13 characters, a line feed after fewer, then spaces (3.10.3.3, 3.10.3.4, 3.10.3.6).
            guard bytes[4] == 0 else { throw Failure(description: "text descriptor's byte 4") }
            if let end = data.firstIndex(of: 0x0A) {
                guard data[(end + 1)...].allSatisfy({ $0 == 0x20 }) else {
                    throw Failure(description: "text padding is not spaces")
                }
            }
        case 0x10:
            guard bytes[4] == 0, data.allSatisfy({ $0 == 0 }) else {
                throw Failure(description: "a dummy descriptor with data")
            }
        default:
            break
        }
        return .display(tag: tag, data: data)
    }

    private static func timing(_ bytes: [UInt8]) -> Timing {
        func twelve(_ low: UInt8, _ high: UInt8) -> Int { Int(low) | Int(high) << 8 }
        return Timing(
            pixelClock: Int(bytes[0]) | Int(bytes[1]) << 8,
            width: twelve(bytes[2], bytes[4] >> 4), horizontalBlanking: twelve(bytes[3], bytes[4] & 0x0F),
            height: twelve(bytes[5], bytes[7] >> 4), verticalBlanking: twelve(bytes[6], bytes[7] & 0x0F),
            horizontalFrontPorch: Int(bytes[8]) | Int(bytes[11] >> 6) << 8,
            horizontalSync: Int(bytes[9]) | Int(bytes[11] >> 4 & 0x03) << 8,
            verticalFrontPorch: Int(bytes[10] >> 4) | Int(bytes[11] >> 2 & 0x03) << 4,
            verticalSync: Int(bytes[10] & 0x0F) | Int(bytes[11] & 0x03) << 4,
            imageWidth: twelve(bytes[12], bytes[14] >> 4), imageHeight: twelve(bytes[13], bytes[14] & 0x0F),
            horizontalBorder: Int(bytes[15]), verticalBorder: Int(bytes[16]), flags: bytes[17])
    }

    // CTA-861-G 7.5: tag 02h, the offset d of the first detailed timing, the data block collection from byte 4 to d,
    // the timings from d, and zeros up to the checksum.
    private static func extensionBlock(_ bytes: [UInt8]) throws -> CTAExtension {
        guard bytes[0] == 0x02 else { throw Failure(description: "extension tag \(bytes[0])") }
        guard bytes[1] == 3 else { throw Failure(description: "CTA extension version \(bytes[1])") }
        let start = Int(bytes[2])
        guard start == 0 || (4...127).contains(start) else { throw Failure(description: "d is \(start)") }
        var blocks: [(tag: Int, payload: [UInt8])] = []
        var offset = 4
        while offset < start {
            let length = Int(bytes[offset] & 0x1F)
            guard offset + 1 + length <= start else { throw Failure(description: "a data block past d") }
            blocks.append((Int(bytes[offset] >> 5), Array(bytes[(offset + 1)..<(offset + 1 + length)])))
            offset += 1 + length
        }
        var timings: [Timing] = []
        var end = start == 0 ? 4 : start
        while start != 0, end + 18 <= 127, bytes[end] != 0 || bytes[end + 1] != 0 {
            timings.append(timing(Array(bytes[end..<(end + 18)])))
            end += 18
        }
        guard bytes[end..<127].allSatisfy({ $0 == 0 }) else { throw Failure(description: "padding is not zeros") }
        return CTAExtension(
            revision: Int(bytes[1]), detailedTimingsOffset: start, underscan: bytes[3] & 0x80 != 0,
            basicAudio: bytes[3] & 0x40 != 0,
            ycbcr444: bytes[3] & 0x20 != 0, ycbcr422: bytes[3] & 0x10 != 0, nativeTimings: Int(bytes[3] & 0x0F),
            dataBlocks: blocks, timings: timings)
    }
}
