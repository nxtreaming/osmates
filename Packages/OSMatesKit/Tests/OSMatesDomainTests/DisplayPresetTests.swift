import Foundation
import OSMatesDomain
import Testing

struct DisplayPresetTests {
    @Test func everyPresetPassesItsSystemsRule() throws {
        for template in MachineTemplate.catalog() {
            let presets = DisplayPreset.presets(for: template)
            #expect(!presets.isEmpty)
            #expect(presets.first?.display == template.display, "\(template.id): its own display first")
            for display in presets.compactMap(\.display) {
                try display.validate(engine: template.engine, system: template.system)
            }
        }
    }

    @Test func linuxDefaultsToNoDisplay() throws {
        let presets = DisplayPreset.presets(for: try #require(MachineTemplate.named("debian-13")))
        #expect(presets.first == DisplayPreset(nil))
        #expect(DisplayPreset.presets(for: .windows).first?.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
    }

    @Test func fitsTheMainScreen() throws {
        let windows = try #require(DisplayPreset.screen(width: 1512, height: 982, backingScale: 2, for: .windows))
        #expect(windows.display?.scale == 2)
        try windows.display?.validate(engine: .hypervisor, system: .windows)
        let mac = try #require(DisplayPreset.screen(width: 1512, height: 982, backingScale: 2, for: .macOS))
        #expect(mac.display == DisplaySpec(width: 1512, height: 982))
    }

    @Test func fitsAThumbnailIntoItsLongSide() {
        let fitted = { (width: Int, height: Int) in
            let size = MachineThumbnail.fitted(width: width, height: height)
            return [size.width, size.height]
        }
        #expect(fitted(2880, 1800) == [960, 600])
        #expect(fitted(1200, 2400) == [480, 960])
        #expect(fitted(640, 480) == [640, 480], "a small picture is not scaled up")
        #expect(fitted(100_000, 1) == [960, 1], "a side is never zero")
    }
}
