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

    // A desktop needs its display, so the creator offers no None (ADR-0136).
    @Test func aDesktopHasNoHeadlessPreset() throws {
        let desktop = try #require(MachineTemplate.named("debian-13-desktop"))
        #expect(
            DisplayPreset.presets(for: desktop).map(\.display) == [
                DisplaySpec(width: 1280, height: 800), DisplaySpec(width: 1920, height: 1200),
            ])
        let screen = try #require(DisplayPreset.screen(width: 1512, height: 982, backingScale: 2, for: desktop))
        #expect(screen.display == DisplaySpec(width: 1512, height: 982))
    }

    // The person installs Linux from an ISO in its window (ADR-0204).
    @Test func linuxFromAnISOHasNoHeadlessPreset() {
        #expect(
            DisplayPreset.presets(for: .linuxISO).map(\.display) == [
                DisplaySpec(width: 1280, height: 800), DisplaySpec(width: 1920, height: 1200),
            ])
    }

    // Omarchy's Retina display comes first, before the desktops' sizes (ADR-0156, ADR-0157).
    @Test func aTemplatesOwnDisplayComesFirst() throws {
        let omarchy = try #require(MachineTemplate.named("omarchy"))
        #expect(
            DisplayPreset.presets(for: omarchy).map(\.display) == [
                DisplaySpec(width: 2880, height: 1800, scale: 2), DisplaySpec(width: 1280, height: 800),
                DisplaySpec(width: 1920, height: 1200),
            ])
    }

    // Xfce keeps its own scale, so its screen stays at one pixel a point; Hyprland picks scale 2 from the display's
    // size, so Omarchy's takes the screen's (ADR-0157).
    @Test func aLinuxScreenTakesItsTemplatesScaleAtMost() throws {
        let desktop = try #require(MachineTemplate.named("debian-13-desktop"))
        let omarchy = try #require(MachineTemplate.named("omarchy"))
        #expect(
            DisplayPreset.screen(width: 1512, height: 982, backingScale: 2, for: desktop)?.display
                == DisplaySpec(width: 1512, height: 982))
        #expect(
            DisplayPreset.screen(width: 1512, height: 982, backingScale: 2, for: omarchy)?.display
                == DisplaySpec(width: 3024, height: 1964, scale: 2))
        #expect(
            DisplayPreset.screen(width: 1920, height: 1080, backingScale: 1, for: omarchy)?.display
                == DisplaySpec(width: 1920, height: 1080))
        #expect(
            DisplayPreset.screen(width: 2560, height: 1440, backingScale: 2, for: omarchy)?.display
                == DisplaySpec(width: 4088, height: 2298, scale: 2), "inside the EDID's 12 bits, in whole points")
    }

    // ADR-0048: a new Mac is sharp on a Retina screen before its window is first resized.
    @Test func macOSDefaultsToRetina() {
        #expect(
            DisplayPreset.presets(for: .macOS).map(\.display) == [
                DisplaySpec(width: 2880, height: 1800, scale: 2), DisplaySpec(width: 1920, height: 1200),
            ])
    }

    @Test func fitsTheMainScreen() throws {
        let windows = try #require(DisplayPreset.screen(width: 1512, height: 982, backingScale: 2, for: .windows))
        #expect(windows.display?.scale == 2)
        try windows.display?.validate(engine: .hypervisor, system: .windows)
        let mac = try #require(DisplayPreset.screen(width: 1512, height: 982, backingScale: 2, for: .macOS))
        #expect(mac.display == DisplaySpec(width: 3024, height: 1964, scale: 2))
        let debian = try #require(MachineTemplate.named("debian-13"))
        let linux = try #require(DisplayPreset.screen(width: 1512, height: 982, backingScale: 2, for: debian))
        #expect(linux.display == DisplaySpec(width: 1512, height: 982))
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
