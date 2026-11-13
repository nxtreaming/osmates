import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// Display > Size > Custom…: whole numbers within what the machine's engine and system take, at its scale and with its
// density (ADR-0044).
@Suite struct CustomDisplaySizeTests {
    @Test func takesASizeWithinTheEnginesLimits() {
        var size = CustomDisplaySize(
            DisplaySpec(width: 2880, height: 1800, scale: 2), engine: .hypervisor, system: .windows)
        #expect(size.width == "2880" && size.height == "1800" && size.problem == nil)
        #expect(!size.canChange, "the size it has")

        size.width = " 2560 "
        size.height = "1600"
        #expect(size.display == DisplaySpec(width: 2560, height: 1600, scale: 2) && size.canChange)
        size.width = "2561"
        #expect(size.problem == .outsideLimits(size.limits) && !size.canChange, "widths go in steps of 8")
        size.width = "1600"
        #expect(size.problem == .outsideLimits(size.limits), "Windows at 200% needs 1024 points across")
        #expect(size.limits.widths == 2048...8184 && size.limits.heights == 1440...8184 && size.limits.step == 8)
        #expect(size.limits.pixels == 16_777_216, "a 5K screen's whole size (ADR-0206)")
    }

    @Test(arguments: ["", "wide", "2560.5", "-2560", "２５６０"])
    func refusesWhatIsNotAWholeNumber(_ text: String) {
        var size = CustomDisplaySize(DisplaySpec(width: 1280, height: 800), engine: .virtualization, system: .linux)
        size.width = text
        #expect(size.display == nil && size.problem == .notANumber && !size.canChange)
    }

    @Test func aMacOSDisplayKeepsItsScaleAndDensity() {
        var size = CustomDisplaySize(
            DisplaySpec(width: 2880, height: 1800, scale: 2, pixelsPerInch: 220), engine: .virtualization,
            system: .macOS)
        size.width = "1921"
        #expect(size.display == DisplaySpec(width: 1921, height: 1800, scale: 2, pixelsPerInch: 220))
        #expect(size.problem == nil && size.canChange && size.limits.step == 1)
    }
}
