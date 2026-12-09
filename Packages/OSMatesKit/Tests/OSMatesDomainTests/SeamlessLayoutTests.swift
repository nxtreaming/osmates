import Foundation
import OSMatesDomain
import Testing

// ADR-0249 point 3: the display's work area fills the screen's visible frame, and guest pixels map to Mac points and
// back.
@Suite struct SeamlessLayoutTests {
    typealias Frame = GuestWindowList.Frame

    // A 13-inch MacBook Air at 2x: the menu bar takes 37 points and the Dock 64 at the bottom.
    static let laptop = MacRect(x: 0, y: 64, width: 1470, height: 855)
    // A 1920 x 1080 screen at 1x to the laptop's right, its Dock 70 points wide on the left.
    static let external = MacRect(x: 1540, y: 0, width: 1850, height: 1055)

    @Test func asksForTheVisibleFrameOnARetinaScreen() {
        let size = SeamlessLayout.displaySize(visibleWidth: 1470, visibleHeight: 855, scale: 2)
        #expect(size == (2936, 1710), "the width in steps of 8")
        let taskbar = PixelInsets(left: 0, top: 0, right: 0, bottom: 96)
        let withTaskbar = SeamlessLayout.displaySize(visibleWidth: 1470, visibleHeight: 855, scale: 2, outside: taskbar)
        #expect(withTaskbar == (2936, 1806))
    }

    @Test func mapsARetinaScreenWithTheTaskbarPastItsBottom() {
        let layout = SeamlessLayout(
            visibleFrame: Self.laptop, scale: 2, displayWidth: 2936, displayHeight: 1806,
            workArea: Frame(left: 0, top: 0, right: 2936, bottom: 1710))
        #expect(layout.origin == MacPoint(x: 1, y: 919), "4 pixels left over, 2 on each side")
        #expect(
            layout.macRect(of: Frame(left: 100, top: 80, right: 1300, bottom: 900))
                == MacRect(x: 51, y: 469, width: 600, height: 410))
        let taskbar = layout.macRect(of: Frame(left: 0, top: 1710, right: 2936, bottom: 1806))
        #expect(taskbar.maxY == Self.laptop.y && taskbar.height == 48, "under the visible frame, where the Dock is")
    }

    @Test func mapsAScreenAtOneXWithTheDockOnTheLeft() {
        let outside = PixelInsets(left: 0, top: 0, right: 0, bottom: 48)
        let size = SeamlessLayout.displaySize(visibleWidth: 1850, visibleHeight: 1055, scale: 1, outside: outside)
        #expect(size == (1848, 1103))
        let layout = SeamlessLayout(
            visibleFrame: Self.external, scale: 1, displayWidth: 1848, displayHeight: 1103,
            workArea: Frame(left: 0, top: 0, right: 1848, bottom: 1055))
        #expect(layout.origin == MacPoint(x: 1541, y: 1055))
        #expect(layout.displayPoint(of: MacPoint(x: 1541, y: 1055)) == DisplayPoint(x: 0, y: 0))
        #expect(layout.macPoint(of: DisplayPoint(x: 0, y: 0)) == MacPoint(x: 1541.5, y: 1054.5))
        #expect(
            layout.macRect(of: Frame(left: 0, top: 0, right: 1848, bottom: 1055))
                == MacRect(x: 1541, y: 0, width: 1848, height: 1055))
    }

    // Windows' taskbar on the left of the guest's display lies left of the visible frame.
    @Test func keepsATaskbarOnTheLeftOutside() {
        let workArea = Frame(left: 96, top: 0, right: 2936, bottom: 1710)
        let outside = PixelInsets(outside: workArea, width: 2936, height: 1710)
        #expect(outside == PixelInsets(left: 96, top: 0, right: 0, bottom: 0))
        let size = SeamlessLayout.displaySize(visibleWidth: 1470, visibleHeight: 855, scale: 2, outside: outside)
        #expect(size == (3032, 1710))
        let layout = SeamlessLayout(
            visibleFrame: Self.laptop, scale: 2, displayWidth: 3032, displayHeight: 1710,
            workArea: Frame(left: 96, top: 0, right: 3032, bottom: 1710))
        let taskbar = layout.macRect(of: Frame(left: 0, top: 0, right: 96, bottom: 1710))
        #expect(taskbar.maxX == 1 && taskbar.width == 48)
        #expect(layout.macRect(of: Frame(left: 96, top: 0, right: 3032, bottom: 1710)).x == 1)
    }

    // A 5K screen at 2x fits whole within viogpudo's framebuffer (ADR-0206).
    @Test func fitsAFiveKScreenWhole() {
        let size = SeamlessLayout.displaySize(visibleWidth: 2560, visibleHeight: 1415, scale: 2)
        #expect(size == (5120, 2830))
    }

    // A 6K screen at 2x is past the framebuffer's pixels: the largest size of its shape the rule allows, centred.
    @Test func centresWhatIsPastTheRule() throws {
        let visible = MacRect(x: 0, y: 0, width: 3008, height: 1667)
        let size = SeamlessLayout.displaySize(visibleWidth: 3008, visibleHeight: 1667, scale: 2)
        #expect(size == (5496, 3049))
        let limits = DisplaySpec.limits(engine: .hypervisor, system: .windows, scale: 2)
        #expect(limits.contains(width: size.width, height: size.height))
        let layout = SeamlessLayout(
            visibleFrame: visible, scale: 2, displayWidth: size.width, displayHeight: size.height, workArea: nil)
        #expect(layout.origin == MacPoint(x: 130, y: 1596))
        let whole = layout.macRect(of: Frame(left: 0, top: 0, right: size.width, bottom: size.height))
        #expect(whole.x - visible.x == visible.maxX - whole.maxX)
        #expect(abs((whole.y - visible.y) - (visible.maxY - whole.maxY)) <= 0.5)
    }

    // A screen under the rule's 1024 by 720 points gets the smallest display, centred over its edges.
    @Test func centresTheSmallestDisplayOverASmallScreen() {
        let size = SeamlessLayout.displaySize(visibleWidth: 1000, visibleHeight: 700, scale: 1)
        #expect(size == (1024, 720))
        let layout = SeamlessLayout(
            visibleFrame: MacRect(x: 0, y: 0, width: 1000, height: 700), scale: 1, displayWidth: 1024,
            displayHeight: 720, workArea: nil)
        #expect(layout.origin == MacPoint(x: -12, y: 710))
    }

    @Test(arguments: [1, 2])
    func pixelsAndPointsMapBothWays(scale: Int) {
        let layout = SeamlessLayout(
            visibleFrame: Self.laptop, scale: scale, displayWidth: 2936, displayHeight: 1806,
            workArea: Frame(left: 0, top: 0, right: 2936, bottom: 1710))
        for pixel in [
            DisplayPoint(x: 0, y: 0), DisplayPoint(x: 2935, y: 1805), DisplayPoint(x: 1000, y: 333),
            DisplayPoint(x: -40, y: 2000),
        ] {
            #expect(layout.displayPoint(of: layout.macPoint(of: pixel)) == pixel)
        }
        let point = MacPoint(x: 700.25, y: 400.75)
        let back = layout.macPoint(of: layout.displayPoint(of: point))
        #expect(abs(back.x - point.x) <= 0.5 / Double(scale) && abs(back.y - point.y) <= 0.5 / Double(scale))
    }

    // Past the display's edges a point stays past them, for the worker to clamp; nothing traps.
    @Test func leavesPointsPastTheDisplayToTheCaller() {
        let layout = SeamlessLayout(
            visibleFrame: Self.laptop, scale: 2, displayWidth: 2936, displayHeight: 1806, workArea: nil)
        let left = layout.displayPoint(of: MacPoint(x: -100, y: 2000))
        #expect(left.x < 0 && left.y < 0)
        _ = layout.displayPoint(of: MacPoint(x: .nan, y: .infinity))
        _ = layout.displayPoint(of: MacPoint(x: -1e300, y: 1e300))
    }

    // An app window never covers the menu bar, the Dock's side or another screen: its place is cut to the display and
    // the visible frame both.
    @Test func cutsAnAppWindowToTheDisplayAndTheVisibleFrame() {
        let layout = SeamlessLayout(
            visibleFrame: Self.laptop, scale: 2, displayWidth: 2936, displayHeight: 1806,
            workArea: Frame(left: 0, top: 0, right: 2936, bottom: 1710))
        #expect(layout.visiblePixels == Frame(left: -2, top: 0, right: 2938, bottom: 1710))
        #expect(layout.shownArea == Frame(left: 0, top: 0, right: 2936, bottom: 1710))
        let inside = Frame(left: 100, top: 80, right: 1300, bottom: 900)
        #expect(layout.cut(inside) == inside)
        #expect(
            layout.cut(Frame(left: -200, top: 1700, right: 300, bottom: 1900))
                == Frame(left: 0, top: 1700, right: 300, bottom: 1710), "not over the taskbar past the visible frame")
        #expect(
            layout.cut(Frame(left: 2900, top: -50, right: 3100, bottom: 100))
                == Frame(left: 2900, top: 0, right: 2936, bottom: 100))
        #expect(layout.cut(Frame(left: 0, top: 1720, right: 300, bottom: 1800)) == nil)
        #expect(layout.cut(Frame(left: -32000, top: -32000, right: -31840, bottom: -31972)) == nil)
    }

    // A display smaller than the screen, centred, cuts its windows itself.
    @Test func cutsToTheDisplayWhereItIsSmallerThanTheScreen() {
        let layout = SeamlessLayout(
            visibleFrame: MacRect(x: 0, y: 0, width: 3008, height: 1667), scale: 2, displayWidth: 5496,
            displayHeight: 3049, workArea: nil)
        #expect(layout.visiblePixels == Frame(left: -260, top: -142, right: 5756, bottom: 3192))
        #expect(layout.shownArea == Frame(left: 0, top: 0, right: 5496, bottom: 3049))
        #expect(
            layout.cut(Frame(left: -100, top: -100, right: 6000, bottom: 4000))
                == Frame(left: 0, top: 0, right: 5496, bottom: 3049))
    }
}
