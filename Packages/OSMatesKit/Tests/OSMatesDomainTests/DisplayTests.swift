import Foundation
import OSMatesDomain
import Testing

// One display rule for every path a size takes (ADR-0044).
@Suite struct DisplayTests {
    func accepts(_ display: DisplaySpec, _ engine: VirtualMachineEngineKind, _ system: GuestOperatingSystem?) -> Bool {
        (try? display.validate(engine: engine, system: system)) != nil
    }

    @Test func scaleIsOneOrTwo() {
        #expect(accepts(DisplaySpec(width: 2880, height: 1800, scale: 2), .hypervisor, .windows))
        #expect(throws: DisplayError.unsupportedScale(3)) {
            try DisplaySpec(width: 2880, height: 1800, scale: 3).validate(engine: .hypervisor, system: .windows)
        }
        #expect(throws: DisplayError.scaleUnavailable(2)) {
            try DisplaySpec(width: 2880, height: 1800, scale: 2).validate(engine: .virtualization, system: nil)
        }
        #expect(throws: DisplayError.scaleUnavailable(2)) {
            try DisplaySpec(width: 2880, height: 1800, scale: 2).validate(engine: .hypervisor, system: nil)
        }
        #expect(accepts(DisplaySpec(width: 1920, height: 1200, scale: 2), .virtualization, .linux))
        #expect(accepts(DisplaySpec(width: 1920, height: 1200, scale: 2), .hypervisor, .linux))
    }

    // On the engine too, as its accelerated GPU's EDID gives the size at the scale (ADR-0157): whole points, and the
    // engine's own widths in steps of 8.
    @Test func linuxOnTheEngineTakesScaleTwoInWholePoints() {
        #expect(accepts(DisplaySpec(width: 2880, height: 1800, scale: 2), .hypervisor, .linux))
        #expect(accepts(DisplaySpec(width: 2880, height: 1801), .hypervisor, .linux))
        #expect(!accepts(DisplaySpec(width: 2880, height: 1801, scale: 2), .hypervisor, .linux))
        #expect(!accepts(DisplaySpec(width: 2884, height: 1800, scale: 2), .hypervisor, .linux))
        let limits = DisplaySpec.limits(engine: .hypervisor, system: .linux, scale: 2)
        #expect(limits == DisplaySpec.Limits(widths: 640...4088, heights: 480...4095, step: 8, heightStep: 2))
        #expect(
            DisplaySpec.fitted(width: 3025, height: 1965, scale: 2, engine: .hypervisor, system: .linux)
                == DisplaySpec(width: 3024, height: 1964, scale: 2))
        #expect(
            DisplaySpec.limits(engine: .hypervisor, system: .windows, scale: 2).heightStep == 1,
            "Windows draws at any height")
    }

    // A Linux display at scale 2 is whole points, since Hyprland draws at 2 only on whole logical pixels (ADR-0157).
    @Test func linuxOnVirtualizationTakesScaleTwoInWholePoints() {
        #expect(accepts(DisplaySpec(width: 2880, height: 1800, scale: 2), .virtualization, .linux))
        #expect(accepts(DisplaySpec(width: 2880, height: 1801), .virtualization, .linux))
        #expect(!accepts(DisplaySpec(width: 2880, height: 1801, scale: 2), .virtualization, .linux))
        let limits = DisplaySpec.limits(engine: .virtualization, system: .linux, scale: 2)
        #expect(limits.heightStep == 2 && limits.step == 8)
        #expect(limits.description == "320 to 4088 pixels wide in steps of 8, and 320 to 4095 high in steps of 2")
        let fitted = { (width: Int, height: Int) in
            DisplaySpec.fitted(width: width, height: height, scale: 2, engine: .virtualization, system: .linux)
        }
        #expect(fitted(2880, 1801) == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(fitted(3025, 1965) == DisplaySpec(width: 3024, height: 1964, scale: 2))
        #expect(fitted(5120, 2880) == DisplaySpec(width: 4088, height: 2298, scale: 2), "a 5K screen")
    }

    // 127 points an inch, so a scale 2 display is 254 pixels an inch and a scale 1 display 127 (ADR-0157).
    @Test func aLinuxDisplaysSizeFollowsItsScale() {
        #expect(DisplaySpec(width: 2880, height: 1800, scale: 2).linuxPhysicalSize == (288, 180))
        #expect(DisplaySpec(width: 1440, height: 900).linuxPhysicalSize == (288, 180), "the same points")
        #expect(DisplaySpec(width: 1280, height: 800).linuxPhysicalSize == (256, 160))
        #expect(DisplaySpec(width: 3024, height: 1963, scale: 2).linuxPhysicalSize == (302, 196))
        for scale in DisplaySpec.scales {
            let display = DisplaySpec(width: 1600 * scale, height: 1000 * scale, scale: scale)
            let size = display.linuxPhysicalSize
            let inches = (Double(size.width * size.width + size.height * size.height)).squareRoot() / 25.4
            let pixels = (Double(display.width * display.width + display.height * display.height)).squareRoot()
            #expect(abs(pixels / inches - 127 * Double(scale)) < 1, "\(pixels / inches) pixels an inch")
        }
    }

    // A Mac display its window made for a Retina screen has two pixels a point (ADR-0048).
    @Test func macOSAllowsScaleTwo() {
        #expect(accepts(DisplaySpec(width: 2880, height: 1800, scale: 2, pixelsPerInch: 218), .virtualization, .macOS))
        #expect(accepts(DisplaySpec(width: 2880, height: 1800, scale: 2), .virtualization, .macOS))
        #expect(DisplaySpec(width: 2880, height: 1800, scale: 2).macPixelsPerInch == 160)
        #expect(DisplaySpec(width: 1920, height: 1200).macPixelsPerInch == 80)
    }

    @Test func pixelsPerInchOnlyForMacDisplays() {
        #expect(throws: DisplayError.densityNeedsMacOS) {
            try DisplaySpec(width: 1920, height: 1200, pixelsPerInch: 110).validate(
                engine: .virtualization, system: .linux)
        }
        #expect(throws: DisplayError.unsupportedDensity(1000)) {
            try DisplaySpec(width: 1920, height: 1200, pixelsPerInch: 1000).validate(
                engine: .virtualization, system: .macOS)
        }
        #expect(
            DisplaySpec(width: 2880, height: 1800, scale: 2, pixelsPerInch: 218)
                .sameSize(as: DisplaySpec(width: 2880, height: 1800, scale: 2)))
    }

    @Test func engineWidthsAreMultiplesOfEightInTheBox() {
        for size in [(640, 480), (1600, 1000), (4088, 4095), (1280, 2000)] {
            #expect(accepts(DisplaySpec(width: size.0, height: size.1), .hypervisor, nil), "\(size)")
        }
        // A detailed timing holds 4095 pixels a side at most, and CVT counts widths in cells of 8.
        for size in [(632, 480), (640, 479), (1601, 1000), (4096, 2304), (4088, 4096), (8192, 8192)] {
            #expect(!accepts(DisplaySpec(width: size.0, height: size.1), .hypervisor, nil), "\(size)")
        }
        let limits = DisplaySpec.limits(engine: .hypervisor, system: nil)
        #expect(
            throws: DisplayError.unsupportedSize(width: 4096, height: 2304, limits: limits)
        ) { try DisplaySpec(width: 4096, height: 2304).validate(engine: .hypervisor, system: nil) }
    }

    @Test func virtualizationKeepsItsRange() {
        #expect(accepts(DisplaySpec(width: 1000, height: 333), .virtualization, .linux))
        #expect(accepts(DisplaySpec(width: 1001, height: 333), .virtualization, .macOS))
        #expect(accepts(DisplaySpec(width: 8192, height: 8192), .virtualization, .macOS))
        #expect(!accepts(DisplaySpec(width: 100, height: 768), .virtualization, .linux))
    }

    // The virtio GPU gives no EDID, and the kernel's CVT mode of 1603 x 900 is 1600 x 900 (ADR-0136). The accelerated
    // GPU's EDID holds 12 bits a side (ADR-0157).
    @Test func linuxWidthsOnVirtualizationGoInStepsOfEight() {
        let limits = DisplaySpec.limits(engine: .virtualization, system: .linux)
        #expect(limits.step == 8 && limits.widths == 320...4088 && limits.heights == 320...4095)
        #expect(limits.heightStep == 1)
        #expect(!accepts(DisplaySpec(width: 4096, height: 2160), .virtualization, .linux))
        #expect(accepts(DisplaySpec(width: 1600, height: 900), .virtualization, .linux))
        #expect(throws: DisplayError.unsupportedSize(width: 1603, height: 900, limits: limits)) {
            try DisplaySpec(width: 1603, height: 900).validate(engine: .virtualization, system: .linux)
        }
        #expect(limits.description.contains("in steps of 8"))
        #expect(
            DisplaySpec.fitted(width: 1283, height: 800, scale: 1, engine: .virtualization, system: .linux)
                == DisplaySpec(width: 1280, height: 800))
        #expect(DisplaySpec.limits(engine: .virtualization, system: .macOS).step == 1)
        #expect(DisplaySpec.limits(engine: .virtualization, system: nil).step == 1)
        #expect(
            DisplaySpec.limits(engine: .hypervisor, system: .linux)
                == DisplaySpec.limits(engine: .hypervisor, system: nil))
    }

    @Test func windowsNeedsTheEffectiveFloor() {
        #expect(accepts(DisplaySpec(width: 2048, height: 1440, scale: 2), .hypervisor, .windows))
        #expect(!accepts(DisplaySpec(width: 2040, height: 1440, scale: 2), .hypervisor, .windows))
        #expect(!accepts(DisplaySpec(width: 2048, height: 1432, scale: 2), .hypervisor, .windows))
        #expect(accepts(DisplaySpec(width: 1024, height: 720), .hypervisor, .windows))
        #expect(!accepts(DisplaySpec(width: 800, height: 600), .hypervisor, .windows))
        #expect(accepts(DisplaySpec(width: 800, height: 600), .hypervisor, .linux))
    }

    @Test func fittingKeepsTheAspectRatio() {
        let fitted = { (width: Int, height: Int, scale: Int, system: GuestOperatingSystem?) in
            DisplaySpec.fitted(width: width, height: height, scale: scale, engine: .hypervisor, system: system)
        }
        #expect(fitted(5120, 2880, 1, .windows) == DisplaySpec(width: 5120, height: 2880), "a 5K screen (ADR-0206)")
        #expect(fitted(6016, 3384, 1, .windows) == DisplaySpec(width: 5456, height: 3072), "64 MiB at most")
        #expect(fitted(5120, 2880, 1, .linux) == DisplaySpec(width: 4088, height: 2299))
        #expect(fitted(3025, 1890, 2, .windows) == DisplaySpec(width: 3024, height: 1890, scale: 2), "zoomed")
        #expect(fitted(1600, 900, 2, .windows) == DisplaySpec(width: 2560, height: 1440, scale: 2), "grown")
        #expect(fitted(2416, 1512, 2, .windows) == DisplaySpec(width: 2416, height: 1512, scale: 2))
        #expect(fitted(10, 10, 1, nil) == DisplaySpec(width: 640, height: 640))
        for (width, height, scale) in [(5120, 2880, 1), (300, 9000, 1), (999, 999, 2), (0, 0, 1)] {
            let display = fitted(width, height, scale, .windows)
            #expect(accepts(display, .hypervisor, .windows), "\(width) x \(height) became \(display)")
        }
    }

    @Test func aSpecWithAnInvalidDisplayIsInvalid() {
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: ""))
        )
        spec.display = DisplaySpec(width: 10_000, height: 768)

        #expect(
            throws: VirtualMachineSpecError.invalidDisplay(
                .unsupportedSize(
                    width: 10_000, height: 768, limits: DisplaySpec.limits(engine: .virtualization, system: nil)))
        ) {
            try spec.validate()
        }
    }

    @Test func resultDescriptionsSayWhatIsPending() {
        let display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        let atSignIn = GuestDisplayState(width: 2880, height: 1800, dpi: 96, scale: 2)
        let shown = DisplayResizeResult(display: display, outcome: .shown, guest: atSignIn)
        #expect(shown.verification.status == .verified)
        #expect(shown.description.contains("200% applies when the user signs in next"))
        #expect(!atSignIn.isScaleInEffect && atSignIn.percent == 100)

        // Windows takes a scale on a user's desktop and draws at it from the sign-in after; what it reported before is
        // of an earlier change.
        let earlier = GuestDisplayState(width: 1920, height: 1200, dpi: 96, scale: 1)
        let atLogin = DisplayResizeResult(display: display, outcome: .pending(reason: .noDesktop), guest: earlier)
        #expect(atLogin.verification.status == .unverified)
        #expect(atLogin.description.contains("no user's desktop is on the screen"))
        #expect(atLogin.description.contains("draws at a new scale from the sign-in after that"))
        #expect(!atLogin.description.contains("Windows draws at 100%"), "\(atLogin)")
        let firmware = DisplayResizeResult(
            display: display, outcome: .pending(reason: .noDriver(reason: "the display driver has not started")))
        #expect(firmware.description.contains("the display driver has not started"))
        let stopped = DisplayResizeResult(display: display, outcome: .pending(reason: .machineStopped))
        #expect(stopped.description.contains("starts with this display"))
        #expect(stopped.description.contains("takes a new scale at the first sign-in and draws at it from the second"))
        #expect(DisplayResizeResult(display: display, outcome: .failed(reason: "no")).verification.status == .failed)
    }

    // `vm resize --json` and vm_resize's structured result name every reason.
    @Test func resultsEncodeTheirReasonsByName() throws {
        let display = DisplaySpec(width: 1920, height: 1200)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func json(_ outcome: DisplayResizeResult.Outcome) throws -> String {
            String(decoding: try encoder.encode(DisplayResizeResult(display: display, outcome: outcome)), as: UTF8.self)
        }

        #expect(
            try json(.pending(reason: .machineStopped)).contains(#""outcome":{"pending":{"reason":"machineStopped"}}"#))
        #expect(try json(.pending(reason: .noDriver(reason: "x"))).contains(#"{"noDriver":{"reason":"x"}}"#))
        #expect(try json(.failed(reason: "no")).contains(#""outcome":{"failed":{"reason":"no"}}"#))
        #expect(try json(.shown).contains(#""outcome":"shown""#))
        for outcome in [DisplayResizeResult.Outcome.pending(reason: .noDesktop), .failed(reason: "no"), .shown] {
            #expect(try !json(outcome).contains("_0"))
        }
    }

    @Test func aGuestAnswersWithTheDisplayItWasAskedFor() {
        let display = DisplaySpec(width: 1600, height: 1000)
        #expect(GuestDisplayState(width: 1600, height: 1000, dpi: 96, scale: 1).answers(display))
        #expect(!GuestDisplayState(width: 1280, height: 800, dpi: 96, scale: 1).answers(display))
        #expect(!GuestDisplayState(width: 1600, height: 1000, dpi: 9, scale: 1).answers(display))
        #expect(!GuestDisplayState(width: 1600, height: 1000, dpi: 96, scale: 2).answers(display))
    }

    @Test func displaysRoundTripWithTheirScale() throws {
        let display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        #expect(try JSONDecoder().decode(DisplaySpec.self, from: JSONEncoder().encode(display)) == display)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(DisplaySpec.self, from: Data(#"{"width": 1920, "height": 1200}"#.utf8))
        }
    }
}
