import Foundation
import Testing

@testable import OSMatesDomain

// A Windows display on the engine reaches a Retina screen's whole size within the 64 MiB viogpudo backs its
// framebuffers with, at a physical size that Windows scales to the machine's scale (ADR-0206).
@Suite struct DisplayRetinaTests {
    static func windows(_ scale: Int) -> DisplaySpec.Limits {
        DisplaySpec.limits(engine: .hypervisor, system: .windows, scale: scale)
    }

    // What the engine reads and reports of a guest's scanout holds every system's displays, Windows' 5K ones too, on
    // either GPU (ADR-0193, amendment of 2026-11-14).
    @Test func theEnginesLargestDisplayHoldsEverySystems() throws {
        let largest = DisplaySpec.engineLargest
        let pixels = try #require(largest.pixels)
        for system in [GuestOperatingSystem.windows, .linux, .macOS, .freeBSD, nil] {
            for scale in DisplaySpec.scales {
                let limits = DisplaySpec.limits(engine: .hypervisor, system: system, scale: scale)
                #expect(largest.widths.lowerBound <= limits.widths.lowerBound, "\(String(describing: system))")
                #expect(largest.widths.upperBound >= limits.widths.upperBound, "\(String(describing: system))")
                #expect(largest.heights.lowerBound <= limits.heights.lowerBound, "\(String(describing: system))")
                #expect(largest.heights.upperBound >= limits.heights.upperBound, "\(String(describing: system))")
                #expect(limits.step % largest.step == 0 && largest.heightStep == 1)
                #expect(
                    limits.widths.upperBound * limits.heights.upperBound <= pixels
                        || limits.pixels.map { $0 <= pixels } == true, "\(String(describing: system))")
            }
        }
        #expect(largest.contains(width: 5120, height: 2880) && largest.contains(width: 4088, height: 4095))
        #expect(!largest.contains(width: 8192, height: 2048) && !largest.contains(width: 4104, height: 4096))
    }

    @Test func windowsTakesA5KScreensWholeSize() throws {
        for (width, height) in [(5120, 2880), (5120, 3200), (4480, 2520), (3456, 2234), (8184, 2048)] {
            try DisplaySpec(width: width, height: height, scale: 2).validate(engine: .hypervisor, system: .windows)
        }
        #expect(Self.windows(2).pixels == 16_777_216 && Self.windows(1).widths.upperBound == 8184)
        for (width, height) in [(6016, 3384), (5120, 3280), (8192, 2048), (5124, 2880)] {
            #expect(
                throws: DisplayError.unsupportedSize(width: width, height: height, limits: Self.windows(2)),
                "\(width) x \(height)"
            ) {
                try DisplaySpec(width: width, height: height, scale: 2).validate(engine: .hypervisor, system: .windows)
            }
        }
        #expect(
            Self.windows(2).description
                == "2048 to 8184 pixels wide in steps of 8, 1440 to 8184 high, and 16777216 pixels at most")
    }

    // Linux on the engine, the spec file's machine without a system and Virtualization.framework keep their rules.
    @Test func otherSystemsKeepTheirRule() {
        for system: GuestOperatingSystem? in [.linux, nil, .macOS] {
            let limits = DisplaySpec.limits(engine: .hypervisor, system: system)
            #expect(limits.widths.upperBound == 4088 && limits.heights.upperBound == 4095 && limits.pixels == nil)
        }
        #expect(DisplaySpec.limits(engine: .virtualization, system: .linux).pixels == nil)
    }

    // A 6K screen's 6016 x 3384 needs 78 MiB; the window asks for the largest size of its shape that fits.
    @Test func aLargerScreenGetsTheLargestSizeOfItsShape() throws {
        let display = DisplaySpec.fitted(width: 6016, height: 3384, scale: 2, engine: .hypervisor, system: .windows)
        #expect(display.width * display.height <= 16_777_216 && display.width % 8 == 0)
        #expect(display.width == 5456 && display.height == 3072)
        try display.validate(engine: .hypervisor, system: .windows)
        let fiveK = DisplaySpec.fitted(width: 5120, height: 2880, scale: 2, engine: .hypervisor, system: .windows)
        #expect(fiveK == DisplaySpec(width: 5120, height: 2880, scale: 2), "the whole 5K screen")
        let linux = DisplaySpec.fitted(width: 5120, height: 2880, scale: 2, engine: .hypervisor, system: .linux)
        #expect(linux.width == 4088 && linux.height == 2298)
    }

    // Machine Settings offers the 5K screen's sizes at 200%.
    @Test func settingsOfferTheSizesOfA5KScreen() {
        let sizes = DisplayPreset.sizes(
            engine: .hypervisor, system: .windows, scale: 2, fittingPoints: 2560, height: 1440)
        #expect(sizes.contains(DisplaySpec(width: 5120, height: 2880, scale: 2)))
        #expect(sizes.contains(DisplaySpec(width: 3840, height: 2400, scale: 2)))
        #expect(!sizes.contains(DisplaySpec(width: 5120, height: 3200, scale: 2)), "taller than the screen")
    }

    // 109 points an inch: 218 pixels an inch at 200%, a 5K display's 27 inches.
    @Test func aWindowsDisplaysSizeIsAppleDisplaysDensity() {
        let fiveK = DisplaySpec(width: 5120, height: 2880, scale: 2).windowsPhysicalSize
        #expect(fiveK.width == 597 && fiveK.height == 336)
        let hundred = DisplaySpec(width: 1920, height: 1080, scale: 1).windowsPhysicalSize
        #expect(hundred.width == 447 && hundred.height == 252)
    }
}
