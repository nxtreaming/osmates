import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesGPU

// A Windows display on the engine up to a Retina screen's whole size, with the physical size that makes Windows' own
// default scale the machine's, and HDR as CTA-861.3 has it; `DecodedEDID` reads every block back by the standards
// alone (ADR-0206).
@Suite struct EDIDRetinaTests {
    static func windows(_ scale: Int) -> DisplaySpec.Limits {
        DisplaySpec.limits(engine: .hypervisor, system: .windows, scale: scale)
    }

    static func edid(_ display: DisplaySpec, hdr: Bool = false) -> EDID? {
        let size = display.windowsPhysicalSize
        return EDID(
            width: display.width, height: display.height, limits: windows(display.scale),
            imageSize: EDID.ImageSize(width: size.width, height: size.height), offersHighRefresh: true,
            highDynamicRange: hdr ? .standard : nil)
    }

    // A 5K display's 5120 pixels pass a detailed timing's 12 bits, so the base block prefers its half, the display in
    // points, at 60 Hz; the image size is the whole display's.
    @Test func prefersTheHalfOfASizePastADetailedTiming() throws {
        let display = DisplaySpec(width: 5120, height: 2880, scale: 2)
        let edid = try #require(Self.edid(display))
        #expect(edid.timingWidth == 2560 && edid.timingHeight == 1440 && edid.highRefreshRate == nil)
        let decoded = try DecodedEDID(edid.bytes)
        #expect(edid.bytes.count == 128 && decoded.extensions.isEmpty, "no 120 Hz timing holds the size")
        let preferred = try #require(decoded.preferred)
        #expect(preferred.width == 2560 && preferred.height == 1440 && abs(preferred.refreshRate - 60) < 0.5)
        #expect(preferred.imageWidth == 597 && preferred.imageHeight == 336, "a 27-inch display at 218 an inch")
        #expect(decoded.imageSizeInCentimetres == (60, 34))
        #expect(decoded.standard.count == 7, "every standard mode is smaller than the display")
        #expect(!decoded.preferredTimingIsNative && decoded.features == 0x04, "the half is not the native size")
    }

    // Each Retina size a window takes on a Mac's screen, at most 64 MiB of framebuffer, has an EDID.
    @Test func describesEveryRetinaSizeTheRuleTakes() throws {
        for (width, height) in [
            (2048, 1440), (2880, 1800), (3024, 1964), (3456, 2234), (4480, 2520), (5120, 2880), (5120, 3200),
            (5456, 3064), (8184, 2048),
        ] {
            let display = DisplaySpec(width: width, height: height, scale: 2)
            let edid = try #require(Self.edid(display), "\(width) x \(height)")
            let decoded = try DecodedEDID(edid.bytes)
            let preferred = try #require(decoded.preferred)
            #expect(preferred.width == edid.timingWidth && preferred.height == edid.timingHeight)
            #expect(edid.timingWidth == width || edid.timingWidth == width / 2)
        }
        for (width, height) in [(6016, 3384), (8192, 2048), (5120, 3280)] {
            #expect(Self.edid(DisplaySpec(width: width, height: height, scale: 2)) == nil, "\(width) x \(height)")
        }
    }

    // Microsoft's default scale (Guidance for Rounded Display Bezels, "Calculating the Windows Default Scale Factor"):
    // the density from the diagonal, the optimal zoom of density x viewing distance / (96 x 28), rounded to the
    // plateaus 1.2, 1.43, 1.78 and 2.32, and capped by the vertical resolution. A monitor is 28 inches away, a laptop's
    // panel 24.5; the display is a monitor to Windows, and both give the machine's scale, from the base block's
    // centimetres and the detailed timing's millimetres alike.
    static func defaultScale(width: Int, height: Int, millimetres: (Double, Double), distance: Double) -> Int {
        let inches = (millimetres.0 * millimetres.0 + millimetres.1 * millimetres.1).squareRoot() / 25.4
        let density = Double(width * width + height * height).squareRoot() / inches
        let zoom = density * distance / (96 * 28)
        let cap =
            switch height {
            case ..<900: 100
            case ..<1080: 125
            case ..<1440: 150
            case ..<1800: 200
            default: 250
            }
        let plateau =
            switch zoom {
            case ..<1.2: 100
            case ..<1.43: 125
            case ..<1.78: 150
            case ..<2.32: 200
            default: 250
            }
        return min(plateau, cap)
    }

    @Test func windowsDefaultScaleIsTheMachines() throws {
        let points = [
            (1024, 720), (1280, 800), (1440, 900), (1470, 956), (1512, 982), (1680, 1050), (1728, 1117), (1920, 1080),
            (1920, 1200), (2240, 1260), (2560, 1440), (2560, 1600),
        ]
        for scale in DisplaySpec.scales {
            for (width, height) in points {
                let display = DisplaySpec.fitted(
                    width: width * scale, height: height * scale, scale: scale, engine: .hypervisor, system: .windows)
                let decoded = try DecodedEDID(try #require(Self.edid(display)).bytes)
                let preferred = try #require(decoded.preferred)
                let sizes = [
                    (
                        Double(decoded.imageSizeInCentimetres.width) * 10,
                        Double(decoded.imageSizeInCentimetres.height) * 10
                    ),
                    (Double(preferred.imageWidth), Double(preferred.imageHeight)),
                ]
                for millimetres in sizes {
                    for distance in [28, 24.5] {
                        let percent = Self.defaultScale(
                            width: display.width, height: display.height, millimetres: millimetres,
                            distance: distance)
                        #expect(percent == 100 * scale, "\(display) at \(distance) inches: \(percent)%")
                    }
                }
            }
        }
    }

    // CTA-861.3's HDR static metadata data block and the colorimetry data block (CTA-861-G 7.5.5, 7.5.13) come before
    // the 120 Hz timing, which d points past.
    @Test func hdrAddsStaticMetadataAndColorimetry() throws {
        let edid = try #require(Self.edid(DisplaySpec(width: 2560, height: 1600, scale: 2), hdr: true))
        let decoded = try DecodedEDID(edid.bytes)
        #expect(edid.bytes.count == 256 && edid.bytes[126] == 1)
        let cta = try #require(decoded.extensions.first)
        #expect(cta.revision == 3 && cta.detailedTimingsOffset == 15 && cta.nativeTimings == 2)
        #expect(cta.extendedBlocks.map(\.code) == [0x06, 0x05], "the colorimetry block last")
        let metadata = try #require(try cta.staticMetadata())
        #expect(metadata.traditionalSDR && metadata.smpteST2084 && !metadata.traditionalHDR && !metadata.hybridLogGamma)
        #expect(metadata.type1)
        #expect(abs((metadata.maximumLuminance ?? 0) - 993.49) < 0.01)
        #expect(metadata.maximumFrameAverageLuminance == 800)
        #expect((metadata.minimumLuminance ?? 0) > 0 && (metadata.minimumLuminance ?? 1) < 0.001)
        let colorimetry = try #require(try cta.colorimetry())
        #expect(colorimetry.rgb2020 && colorimetry.colorimetries == 0x80, "BT.2020 RGB alone")
        #expect(!colorimetry.dciP3 && colorimetry.metadataProfiles == 0)
        let timing = try #require(cta.timings.first)
        #expect(timing.width == 2560 && timing.height == 1600 && abs(timing.refreshRate - 120) < 1)
    }

    // A display past a detailed timing's 120 Hz has the blocks alone, and a 5K one no native timing.
    @Test func hdrWithoutA120HzTiming() throws {
        let edid = try #require(Self.edid(DisplaySpec(width: 5120, height: 2880, scale: 2), hdr: true))
        let cta = try #require(try DecodedEDID(edid.bytes).extensions.first)
        #expect(cta.detailedTimingsOffset == 15 && cta.timings.isEmpty && cta.nativeTimings == 0)
        #expect(try cta.staticMetadata() != nil && cta.colorimetry() != nil)
        let alone = try #require(Self.edid(DisplaySpec(width: 3840, height: 2400, scale: 2), hdr: true))
        let other = try #require(try DecodedEDID(alone.bytes).extensions.first)
        #expect(other.timings.isEmpty && other.nativeTimings == 1, "the base block's timing is the display's own")
    }

    // The base block calls its preferred timing native exactly where the CTA-861 extension counts it as native: the
    // display's own size, not the half of one past a detailed timing (E-EDID 1.4 3.6.4, CTA-861-G 7.5).
    @Test func thePreferredTimingIsNativeOnlyAtTheDisplaysSize() throws {
        for (width, height) in [(2560, 1600), (2880, 1800), (3840, 2400), (4096, 2304), (5120, 2880), (5456, 3064)] {
            let edid = try #require(Self.edid(DisplaySpec(width: width, height: height, scale: 2), hdr: true))
            let decoded = try DecodedEDID(edid.bytes)
            let cta = try #require(decoded.extensions.first)
            let ownSize = edid.timingWidth == width && edid.timingHeight == height
            #expect(decoded.preferredTimingIsNative == ownSize, "\(width) x \(height)")
            #expect(decoded.preferredTimingIsNative == (cta.nativeTimings > 0), "\(width) x \(height)")
        }
    }

    // HDR changes the base block only where it counts the extension and sums the block; without it nothing changes.
    @Test func aDisplayWithoutHDRKeepsItsBytes() throws {
        for display in [DisplaySpec(width: 2880, height: 1800, scale: 2), DisplaySpec(width: 3840, height: 2400)] {
            let without = try #require(Self.edid(display)).bytes
            let with = try #require(Self.edid(display, hdr: true)).bytes
            let differ = (0..<128).filter { without[$0] != with[$0] }
            #expect(differ.allSatisfy { [126, 127].contains($0) }, "\(display): \(differ)")
            #expect(
                try #require(EDID(width: display.width, height: display.height, limits: Self.windows(display.scale)))
                    .bytes
                    == EDID(
                        width: display.width, height: display.height, limits: Self.windows(display.scale),
                        highDynamicRange: nil)?.bytes)
        }
    }

    // viogpudo 0.1.302 reads every byte from 4 to d - 2 of the first extension as a VIC, below 128 from its table,
    // the entry before it for 0 (ADR-0189). With HDR it reads no 0, and only VICs 1, 5 and 6, of which 5 adds
    // 1920 x 540 to its list.
    @Test func theSignedDriverReadsNoZeroFromTheHDRBlocks() throws {
        let bytes = try #require(Self.edid(DisplaySpec(width: 2880, height: 1800, scale: 2), hdr: true)).bytes
        let cta = Array(bytes[128..<256])
        let read = Array(cta[4..<(Int(cta[2]) - 1)])
        #expect(!read.contains(0))
        #expect(Set(read.filter { $0 < 128 }) == [1, 5, 6])
    }

    // The luminance codes are CTA-861-G's: 50 x 2^(code / 32) cd/m².
    @Test func theStandardRangeIsAboutAThousandNits() {
        let range = EDID.HighDynamicRange.standard
        #expect(abs(range.maximumNits - 993.49) < 0.01)
        #expect(EDID.HighDynamicRange.nits(range.maximumFrameAverageLuminance) == 800)
        #expect(abs(range.minimumNits - 0.000153) < 1e-6)
    }
}
