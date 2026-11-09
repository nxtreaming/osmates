import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesGPU

// The EDID describes every size of the engine's display rule, which a detailed timing can hold (ADR-0044).
@Suite struct EDIDTests {
    static let engine = DisplaySpec.limits(engine: .hypervisor, system: nil)

    // The preferred timing's clock in 10 kHz, its size, and its refresh rate from the totals.
    func preferred(_ edid: [UInt8]) -> (clock: Int, width: Int, height: Int, refresh: Double) {
        let clock = Int(edid[54]) | Int(edid[55]) << 8
        let width = Int(edid[56]) | Int(edid[58] >> 4) << 8
        let horizontalBlank = Int(edid[57]) | Int(edid[58] & 0xF) << 8
        let height = Int(edid[59]) | Int(edid[61] >> 4) << 8
        let verticalBlank = Int(edid[60]) | Int(edid[61] & 0xF) << 8
        let refresh = Double(clock) * 10_000 / Double((width + horizontalBlank) * (height + verticalBlank))
        return (clock, width, height, refresh)
    }

    @Test func preferredTimingFollowsTheSize() throws {
        // CVT reduced blanking: 71, 337.75, 592.5 and 641.5 MHz.
        for (width, height, clock) in [
            (1280, 800, 7100), (2880, 1800, 33775), (3840, 2400, 59250), (4000, 2500, 64150),
        ] {
            let edid = try #require(EDID(width: width, height: height, limits: Self.engine)).bytes
            #expect(edid.count == 128 && edid.reduce(0, &+) == 0, "the checksum")
            let timing = preferred(edid)
            #expect(timing.clock == clock && timing.width == width && timing.height == height, "\(width) x \(height)")
            #expect(abs(timing.refresh - 60) < 0.5, "\(timing.refresh) Hz")
        }
    }

    // 4088 x 2555 needs 669.75 MHz at 60 Hz, more than two bytes of 10 kHz hold.
    @Test func fallsBackTo30HzWhenSixtyDoesNotFit() throws {
        for (width, height, clock) in [(4088, 2555, 33000), (4088, 4095, 52925)] {
            let edid = try #require(EDID(width: width, height: height, limits: Self.engine))
            #expect(edid.refreshRate == 30)
            let timing = preferred(edid.bytes)
            #expect(timing.clock == clock && timing.width == width && timing.height == height)
            #expect(abs(timing.refresh - 30) < 0.5, "\(timing.refresh) Hz")
        }
    }

    @Test func refusesSizesOutsideTheRuleWithoutTrapping() {
        for (width, height) in [(4096, 2304), (4088, 4096), (8192, 8192), (1601, 1000), (320, 240)] {
            #expect(EDID(width: width, height: height, limits: Self.engine) == nil, "\(width) x \(height)")
        }
    }

    @Test func listsStandardTimingsUpToThePreferredSize() throws {
        let small = try #require(EDID(width: 1280, height: 800, limits: Self.engine)).bytes
        #expect(Array(small[35...37]) == [0x21, 0x08, 0x00], "640x480, 800x600 and 1024x768")
        #expect(Array(small[38..<42]) == [129, 0xC0, 129, 0x00], "1280x720 and 1280x800")
        #expect(small[42..<54].allSatisfy { $0 == 0x01 }, "unused")
        let tiny = try #require(EDID(width: 800, height: 600, limits: Self.engine)).bytes
        #expect(Array(tiny[35...37]) == [0x21, 0x00, 0x00])
        #expect(tiny[38..<54].allSatisfy { $0 == 0x01 })
        let large = try #require(EDID(width: 2880, height: 1800, limits: Self.engine)).bytes
        #expect(large[38..<52].allSatisfy { $0 != 0x01 } && Array(large[52..<54]) == [0x01, 0x01], "all seven")
    }

    // Windows' per-monitor default scale comes from the image size; the host sets the scale instead.
    @Test func leavesTheImageSizeUnknown() throws {
        let edid = try #require(EDID(width: 2880, height: 1800, limits: Self.engine)).bytes
        #expect(edid[21] == 0 && edid[22] == 0)
        #expect(Array(edid[66..<69]) == [0, 0, 0], "the detailed timing's image size")
    }

    // Virtualization.framework's Linux machines go up to 8192 pixels a side; past 4095 a detailed timing cannot say it.
    @Test func refusesASideOverTwelveBits() throws {
        let linux = DisplaySpec.limits(engine: .virtualization, system: .linux)
        #expect(EDID(width: 4096, height: 2160, limits: linux) == nil)
        #expect(EDID(width: 2880, height: 4096, limits: linux) == nil)
        let edid = try #require(EDID(width: 2880, height: 1800, limits: linux))
        #expect(edid.bytes == EDID(width: 2880, height: 1800, limits: Self.engine)?.bytes)
        #expect(Array(edid.bytes[8..<12]) == [0x3E, 0x6D, 0x01, 0x00], "OSM, product 1 (ADR-0057)")
    }
}
