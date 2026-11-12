import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesGPU

// The engine's EDID offers its size at 120 Hz too, in a CTA-861 extension, wherever a detailed timing holds the clock;
// `DecodedEDID` reads every block back by the standards alone (ADR-0189).
@Suite struct EDIDRefreshTests {
    static let engine = DisplaySpec.limits(engine: .hypervisor, system: nil)

    // CVT 1.2 reduced blanking (5.4), computed here from the standard: the pixel clock in 10 kHz, the vertical
    // blanking and sync in lines.
    static func reducedBlanking(width: Int, height: Int, rate: Double)
        -> (clock: Int, verticalBlanking: Int, verticalSync: Int)
    {
        let verticalSync: Int
        if height % 3 == 0, height * 4 / 3 == width {
            verticalSync = 4
        } else if height % 9 == 0, height * 16 / 9 == width {
            verticalSync = 5
        } else if height % 10 == 0, height * 16 / 10 == width {
            verticalSync = 6
        } else if height % 4 == 0, height * 5 / 4 == width {
            verticalSync = 7
        } else if height % 9 == 0, height * 15 / 9 == width {
            verticalSync = 7
        } else {
            verticalSync = 10
        }
        let estimatedLinePeriod = (1_000_000 / rate - 460) / Double(height)
        let blanking = max(Int(460 / estimatedLinePeriod) + 1, 3 + verticalSync + 6)
        let megahertz =
            0.25 * (rate * Double(height + blanking) * Double(width + 160) / 1_000_000 / 0.25).rounded(.down)
        return (Int((megahertz * 100).rounded()), blanking, verticalSync)
    }

    // CVT rounds the clock down to a step of 0.25 MHz, 25 of the descriptor's units, which slows the rate by up to
    // that part of the clock.
    static func isNear(_ timing: DecodedEDID.Timing, _ rate: Double) -> Bool {
        let rounded = Double(timing.pixelClock) / Double(timing.pixelClock + 25)
        return timing.refreshRate <= rate + 1e-9 && timing.refreshRate > rate * rounded
    }

    @Test func offersTheSizeAt120HzInACTAExtension() throws {
        // 146.25, 285.5, 317 and 552.75 MHz.
        for (width, height, clock) in [
            (1280, 800, 14625), (1920, 1080, 28550), (1920, 1200, 31700), (2560, 1600, 55275),
        ] {
            let edid = try #require(EDID(width: width, height: height, limits: Self.engine, offersHighRefresh: true))
            #expect(edid.refreshRate == 60 && edid.highRefreshRate == 120)
            let bytes = edid.bytes
            #expect(bytes.count == 256 && bytes[126] == 1, "one extension")
            let decoded = try DecodedEDID(bytes)
            let preferred = try #require(decoded.preferred)
            #expect(preferred.width == width && preferred.height == height && abs(preferred.refreshRate - 60) < 0.5)
            let cta = try #require(decoded.extensions.first)
            #expect(cta.revision == 3 && cta.detailedTimingsOffset == 4)
            #expect(cta.dataBlocks.isEmpty && cta.videoCodes.isEmpty)
            #expect(cta.nativeTimings == 2 && !cta.underscan && !cta.basicAudio && !cta.ycbcr444 && !cta.ycbcr422)
            #expect(cta.timings.count == 1)
            let fast = try #require(cta.timings.first)
            #expect(fast.width == width && fast.height == height && fast.pixelClock == clock, "\(width) x \(height)")
            #expect(abs(fast.refreshRate - 120) < 0.5, "\(fast.refreshRate) Hz")
            #expect(fast.imageWidth == 0 && fast.imageHeight == 0, "the size stays unknown, as in the base block")
        }
    }

    // viogpudo 0.1.302 takes every byte from 4 to d - 2 of a CTA extension of version 3 for a VIC, and indexes its
    // table with it less one, so a zero would read before the table (AddEdidModes, GetVICResolution); with d at 4 it
    // reads none.
    @Test func givesViogpudoNoBytesToReadAsVideoCodes() throws {
        let bytes = try #require(EDID(width: 1920, height: 1200, limits: Self.engine, offersHighRefresh: true)).bytes
        let cta = Array(bytes[128..<256])
        #expect(cta[0] >= 2 && cta[1] >= 3, "the driver takes the block")
        #expect(cta[2] <= 4, "and finds no codes")
    }

    // At heights where 460 µs is a whole number of lines CVT still adds one.
    @Test func everyTimingIsCVTReducedBlanking() throws {
        for (width, height) in [
            (640, 480), (1280, 800), (1920, 1080), (1600, 1200), (1280, 1024), (1920, 1181), (1920, 2362), (1920, 2431),
            (2000, 1200), (2560, 1600),
        ] {
            let decoded = try DecodedEDID(
                try #require(EDID(width: width, height: height, limits: Self.engine, offersHighRefresh: true)).bytes)
            #expect(decoded.timings.count == 2, "\(width) x \(height)")
            for (timing, rate) in zip(decoded.timings, [60.0, 120.0]) {
                let expected = Self.reducedBlanking(width: width, height: height, rate: rate)
                #expect(timing.pixelClock == expected.clock, "\(width) x \(height) at \(rate) Hz")
                #expect(timing.horizontalBlanking == 160 && timing.horizontalFrontPorch == 48)
                #expect(timing.horizontalSync == 32 && timing.verticalFrontPorch == 3)
                #expect(timing.verticalBlanking == expected.verticalBlanking, "\(width) x \(height) at \(rate) Hz")
                #expect(timing.verticalSync == expected.verticalSync, "\(width) x \(height)")
                #expect(timing.verticalBlankingTime >= 460 && timing.verticalBlanking - 3 - timing.verticalSync >= 6)
                #expect(!timing.isInterlaced && timing.isDigitalSeparateSync)
                #expect(timing.horizontalSyncIsPositive && !timing.verticalSyncIsPositive)
                #expect(timing.horizontalBorder == 0 && timing.verticalBorder == 0)
            }
        }
    }

    // 2880 x 1800 needs 695.25 MHz at 120 Hz, more than two bytes of 10 kHz hold.
    @Test func keepsOneBlockWhereTheClockDoesNotFit() throws {
        for (width, height) in [(2880, 1800), (2568, 1904), (3024, 1964), (4000, 2500), (4088, 2555)] {
            let offered = try #require(
                EDID(width: width, height: height, limits: Self.engine, offersHighRefresh: true))
            let plain = try #require(EDID(width: width, height: height, limits: Self.engine))
            #expect(offered.highRefreshRate == nil && offered.bytes == plain.bytes, "\(width) x \(height)")
            let decoded = try DecodedEDID(offered.bytes)
            #expect(decoded.extensions.isEmpty && decoded.timings.count == 1)
        }
    }

    @Test func theBaseBlockChangesOnlyInItsExtensionCount() throws {
        for (width, height) in [(1280, 800), (1920, 1200), (2560, 1600)] {
            let offered = try #require(
                EDID(width: width, height: height, limits: Self.engine, offersHighRefresh: true)
            ).bytes
            let plain = try #require(EDID(width: width, height: height, limits: Self.engine)).bytes
            #expect((0..<128).filter { offered[$0] != plain[$0] } == [126, 127])
        }
    }

    // Each width of the rule at heights around every boundary: two blocks exactly where CVT's 120 Hz clock fits.
    @Test func everyWidthOfTheEngineDecodes() throws {
        let heights = [
            480, 768, 900, 1080, 1181, 1200, 1440, 1600, 1696, 1697, 1800, 2160, 2362, 2431, 2555, 3543, 4095,
        ]
        for width in stride(from: 640, through: 4088, by: 8) {
            for height in heights {
                let edid = try #require(
                    EDID(width: width, height: height, limits: Self.engine, offersHighRefresh: true))
                let decoded = try DecodedEDID(edid.bytes)
                #expect(decoded.manufacturer == "OSM" && decoded.product == 1)
                #expect(decoded.isDigital && decoded.bitsPerColor == 8 && decoded.established.contains("640x480@60"))
                #expect(
                    decoded.standard.allSatisfy { $0.width <= width && $0.height <= height && $0.refreshRate == 60 })
                let preferred = try #require(decoded.preferred)
                #expect(preferred.width == width && preferred.height == height)
                #expect(Self.isNear(preferred, Double(edid.refreshRate)), "\(width) x \(height)")
                let fits = Self.reducedBlanking(width: width, height: height, rate: 120).clock <= 65535
                #expect(decoded.extensions.count == (fits ? 1 : 0), "\(width) x \(height)")
                guard fits, let fast = decoded.extensions.first?.timings.first else { continue }
                #expect(fast.width == width && fast.height == height && Self.isNear(fast, 120), "\(width) x \(height)")
            }
        }
    }

    // Virtualization.framework's accelerated Linux display is not offered the rate: its EDID stays one block.
    @Test func theLinuxEDIDStaysOneBlock() throws {
        let linux = DisplaySpec.limits(engine: .virtualization, system: .linux, scale: 2)
        let edid = try #require(
            EDID(width: 2880, height: 1800, limits: linux, imageSize: EDID.ImageSize(width: 288, height: 180)))
        let decoded = try DecodedEDID(edid.bytes)
        #expect(edid.bytes.count == 128 && decoded.extensions.isEmpty)
        #expect(decoded.imageSizeInCentimetres == (29, 18))
        #expect(decoded.preferred?.imageWidth == 288 && decoded.preferred?.imageHeight == 180)
    }
}
