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

    // Without a size the EDID says none, as the engine's 2D GPU gives a Linux display; a Windows display's comes from
    // its scale (ADR-0206).
    @Test func leavesTheImageSizeUnknown() throws {
        let edid = try #require(EDID(width: 2880, height: 1800, limits: Self.engine)).bytes
        #expect(edid[21] == 0 && edid[22] == 0)
        #expect(Array(edid[66..<69]) == [0, 0, 0], "the detailed timing's image size")
    }

    // Past 4095 pixels a side a detailed timing cannot say it, which is why Linux's rule stops there (ADR-0157).
    @Test func refusesASideOverTwelveBits() throws {
        let linux = DisplaySpec.limits(engine: .virtualization, system: .linux)
        #expect(EDID(width: 4096, height: 2160, limits: linux) == nil)
        #expect(EDID(width: 2880, height: 4096, limits: linux) == nil)
        let edid = try #require(EDID(width: 2880, height: 1800, limits: linux))
        #expect(edid.bytes == EDID(width: 2880, height: 1800, limits: Self.engine)?.bytes)
        #expect(Array(edid.bytes[8..<12]) == [0x3E, 0x6D, 0x01, 0x00], "OSM, product 1 (ADR-0057)")
    }

    // A Linux display's size: whole centimetres in the base block, millimetres in the detailed timing (ADR-0157).
    @Test func writesTheImageSize() throws {
        let linux = DisplaySpec.limits(engine: .virtualization, system: .linux, scale: 2)
        let edid = try #require(
            EDID(width: 2880, height: 1800, limits: linux, imageSize: EDID.ImageSize(width: 288, height: 180))
        ).bytes
        #expect(edid.count == 128 && edid.reduce(0, &+) == 0, "the checksum")
        #expect(edid[21] == 29 && edid[22] == 18, "28.8 and 18 cm")
        #expect(Array(edid[66..<69]) == [0x20, 0xB4, 0x10], "288 and 180 mm, their high nibbles last")
        let unknown = try #require(EDID(width: 2880, height: 1800, limits: linux)).bytes
        let differ = (0..<128).filter { edid[$0] != unknown[$0] }
        #expect(differ == [21, 22, 66, 67, 68, 127], "the size alone, and the checksum: \(differ)")
    }

    @Test func refusesAnImageSizeTheBaseBlockCannotHold() {
        let linux = DisplaySpec.limits(engine: .virtualization, system: .linux)
        for (width, height) in [(0, 180), (288, 4), (2555, 180), (288, 4096)] {
            #expect(
                EDID(width: 1440, height: 900, limits: linux, imageSize: EDID.ImageSize(width: width, height: height))
                    == nil, "\(width) x \(height) mm")
        }
        #expect(EDID(width: 1440, height: 900, limits: linux, imageSize: EDID.ImageSize(width: 5, height: 2554)) != nil)
    }

    // What a guest takes from the EDID: Linux gives a connector the base block's centimetres as millimetres, Hyprland
    // takes scale 2 above 200 pixels an inch and 1.5 above 140 (src/output/Monitor.cpp, getDefaultScale, 0.57.2), and
    // GNOME the whole scale nearest its 135 pixels an inch below 20 inches, 110 above, less 0.125
    // (src/backends/meta-monitor.c, calculate_scale). Both pick the display's scale at the sizes of Mac screens and
    // windows; GNOME reads 16 x 9 and 16 x 10 cm as an aspect ratio, which windows of about 800 x 450 and 800 x 500
    // points have (ADR-0157).
    @Test func desktopsThatScaleByDensityPickTheDisplaysScale() throws {
        let points = [
            (1024, 640), (1280, 720), (1280, 800), (1440, 900), (1470, 956), (1512, 982), (1680, 1050), (1728, 1117),
            (1920, 1080), (1920, 1200), (2040, 1200),
        ]
        for scale in DisplaySpec.scales {
            for (width, height) in points {
                let display = DisplaySpec.fitted(
                    width: width * scale, height: height * scale, scale: scale, engine: .virtualization,
                    system: .linux)
                let size = display.linuxPhysicalSize
                let edid = try #require(
                    EDID(
                        width: display.width, height: display.height,
                        limits: DisplaySpec.limits(engine: .virtualization, system: .linux, scale: scale),
                        imageSize: EDID.ImageSize(width: size.width, height: size.height))
                ).bytes
                let millimetres = (Double(edid[21]) * 10, Double(edid[22]) * 10)
                let inches = (millimetres.0 * millimetres.0 + millimetres.1 * millimetres.1).squareRoot() / 25.4
                let pixels = Double(display.width * display.width + display.height * display.height).squareRoot()
                let density = pixels / inches
                let hyprland = density > 200 ? 2.0 : density > 140 ? 1.5 : 1.0
                #expect(hyprland == Double(scale), "Hyprland at \(display): \(density) pixels an inch")
                let perfect = density / (inches < 20 ? 135 : 110) - 0.125
                let gnome = [1.0, 2.0].min { abs($0 - perfect) < abs($1 - perfect) }
                #expect(gnome == Double(scale), "GNOME at \(display): \(perfect)")
            }
        }
    }

    // A port's monitor has its serial number in the ID serial and a display product serial descriptor, so that the
    // guest agent matches outputs to ports; without one both stay as before (ADR-0226).
    @Test func aPortsSerialNamesIt() throws {
        let edid = try #require(EDID(width: 1920, height: 1200, limits: Self.engine, serial: 3)).bytes
        #expect(edid[12...15] == [3, 0, 0, 0])
        #expect(edid[72...76] == [0, 0, 0, 0xFC, 0], "the name stays")
        #expect(edid[90...94] == [0, 0, 0, 0xFF, 0])
        #expect(Array(edid[95...96]) == Array("3".utf8) + [0x0A])
        #expect(edid[108...111] == [0, 0, 0, 0x10], "the other dummy descriptor stays")
        #expect(edid[..<128].reduce(0, &+) == 0, "the checksum")
        let plain = try #require(EDID(width: 1920, height: 1200, limits: Self.engine)).bytes
        #expect(plain[12...15] == [0, 0, 0, 0] && plain[90...94] == [0, 0, 0, 0x10, 0])
    }
}
