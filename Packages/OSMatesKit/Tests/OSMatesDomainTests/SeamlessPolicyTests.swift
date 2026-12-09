import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0249 points 4, 8 and 9: which guest windows show, when a press or a key would reach another window, and the
// order the Mac's windows give the guest's.
@Suite struct SeamlessPolicyTests {
    typealias Frame = GuestWindowList.Frame

    static func window(
        _ handle: UInt64, z: Int, process: UInt32 = 4120,
        frame: Frame = Frame(left: 200, top: 100, right: 1400, bottom: 900),
        kind: GuestWindowList.Kind = .main, ownedBy: UInt64 = 0, topmost: Bool = false, activates: Bool = true,
        elevated: Bool = false, state: GuestWindowList.State = .normal
    ) -> GuestWindowList.Window {
        FakeGuestDesktop.window(
            handle, z: z, process: process, frame: frame, kind: kind, ownedBy: ownedBy, state: state, topmost: topmost,
            activates: activates, elevated: elevated)
    }

    // MARK: - Which windows show

    @Test func showsWindowsOnTheDisplayFrontToBack() {
        let list = FakeGuestDesktop.list([
            Self.window(3, z: 5),
            Self.window(1, z: 1),
            Self.window(2, z: 3, frame: Frame(left: 3000, top: 0, right: 3600, bottom: 400)),
            Self.window(
                4, z: 4, frame: Frame(left: -32000, top: -32000, right: -31840, bottom: -31972), state: .minimized),
            Self.window(5, z: 2, frame: Frame(left: -600, top: -400, right: 10, bottom: 10)),
        ])
        #expect(SeamlessPolicy.shown(list).map(\.handle) == [1, 5, 4, 3])
    }

    @Test func showsTheSixtyFourNearestTheTop() {
        let list = FakeGuestDesktop.list((0..<100).reversed().map { Self.window(UInt64($0 + 1), z: $0) })
        let shown = SeamlessPolicy.shown(list)
        #expect(shown.count == 64)
        #expect(shown.map(\.z) == Array(0..<64))
    }

    @Test func showsNothingWithoutADisplay() {
        var list = FakeGuestDesktop.list([Self.window(1, z: 0)])
        list.display = nil
        list.workArea = nil
        #expect(SeamlessPolicy.shown(list).isEmpty)
    }

    // MARK: - Presses

    @Test func aWindowAboveCoversTheTarget() {
        let list = FakeGuestDesktop.list([
            Self.window(1, z: 0, process: 900, frame: Frame(left: 100, top: 100, right: 500, bottom: 500)),
            Self.window(2, z: 1),
        ])
        #expect(SeamlessPolicy.covered(list, at: DisplayPoint(x: 300, y: 300), target: 2))
        #expect(!SeamlessPolicy.covered(list, at: DisplayPoint(x: 600, y: 300), target: 2), "outside the cover")
        #expect(!SeamlessPolicy.covered(list, at: DisplayPoint(x: 300, y: 300), target: 1), "nothing above it")
        #expect(!SeamlessPolicy.covered(list, at: DisplayPoint(x: 300, y: 300), target: 99), "no such window")
    }

    @Test func theTargetsOwnPopupsMenusAndTipsDoNotCover() {
        let over = Frame(left: 100, top: 100, right: 500, bottom: 500)
        let list = FakeGuestDesktop.list([
            Self.window(10, z: 0, process: 777, frame: over, kind: .popup, ownedBy: 11),
            Self.window(
                11, z: 1, frame: Frame(left: 1000, top: 100, right: 1300, bottom: 400), kind: .owned, ownedBy: 2),
            Self.window(12, z: 2, frame: over, kind: .menu),
            Self.window(13, z: 3, process: 777, frame: over, kind: .tip, ownedBy: 2),
            Self.window(2, z: 4),
        ])
        let point = DisplayPoint(x: 300, y: 300)
        #expect(!SeamlessPolicy.covered(list, at: point, target: 2), "a popup owned two deep, a menu, a tip")
        var otherMenu = list
        otherMenu.windows[2].process = 555
        #expect(SeamlessPolicy.covered(otherMenu, at: point, target: 2), "another program's menu")
        var dialog = list
        dialog.windows[1].frame = over
        #expect(SeamlessPolicy.covered(dialog, at: point, target: 2), "an owned dialog takes the press")
    }

    @Test func aMinimisedWindowCoversNothing() {
        let list = FakeGuestDesktop.list([
            Self.window(1, z: 0, frame: Frame(left: 0, top: 0, right: 2944, bottom: 1920), state: .minimized),
            Self.window(2, z: 1),
        ])
        #expect(!SeamlessPolicy.covered(list, at: DisplayPoint(x: 300, y: 300), target: 2))
    }

    @Test func readsPointsOnTheDisplayNotTheVirtualScreen() {
        var list = FakeGuestDesktop.list([
            Self.window(1, z: 0, process: 900, frame: Frame(left: -1820, top: 180, right: -1420, bottom: 580)),
            Self.window(2, z: 1, frame: Frame(left: -1900, top: 100, right: -700, bottom: 900)),
        ])
        list.display = GuestWindowList.Display(x: -1920, y: 100, width: 2944, height: 1920, dpi: 192)
        #expect(SeamlessPolicy.covered(list, at: DisplayPoint(x: 200, y: 200), target: 2))
        #expect(!SeamlessPolicy.covered(list, at: DisplayPoint(x: 600, y: 200), target: 2))
    }

    // MARK: - Keys

    @Test func keysReachTheKeyWindowItsOwnedWindowsAndItsProcess() {
        var list = FakeGuestDesktop.list([
            Self.window(1, z: 0, process: 900, kind: .owned, ownedBy: 2),
            Self.window(2, z: 1, process: 900, kind: .owned, ownedBy: 3),
            Self.window(3, z: 2),
            Self.window(4, z: 3, process: 4120, kind: .tool),
            Self.window(5, z: 4, process: 555),
        ])
        list.foreground = 3
        #expect(SeamlessPolicy.keysReach(list, keyWindow: 3))
        list.foreground = 1
        #expect(SeamlessPolicy.keysReach(list, keyWindow: 3), "owned two deep")
        list.foreground = 4
        #expect(SeamlessPolicy.keysReach(list, keyWindow: 3), "the same process")
        list.foreground = 5
        #expect(!SeamlessPolicy.keysReach(list, keyWindow: 3))
        list.foreground = 0
        #expect(!SeamlessPolicy.keysReach(list, keyWindow: 3))
        list.foreground = 3
        #expect(!SeamlessPolicy.keysReach(list, keyWindow: 1), "a window is not owned by what it owns")
    }

    // MARK: - Order

    @Test func sendsTheMacsOrderOnlyWhenTheGuestsDiffers() {
        let list = FakeGuestDesktop.list([Self.window(1, z: 0), Self.window(2, z: 4), Self.window(3, z: 9)])
        #expect(SeamlessPolicy.arrangement(macOrder: [1, 2, 3], list: list) == nil)
        #expect(SeamlessPolicy.arrangement(macOrder: [2, 1, 3], list: list) == [2, 1, 3])
        #expect(SeamlessPolicy.arrangement(macOrder: [3], list: list) == nil)
        #expect(SeamlessPolicy.arrangement(macOrder: [], list: list) == nil)
        #expect(SeamlessPolicy.arrangement(macOrder: [3, 77, 3, 1], list: list) == [3, 1], "unknown and repeated")
    }

    @Test func putsEachOwnedWindowRightAboveTheOneItIsOwnedBy() {
        let list = FakeGuestDesktop.list([
            Self.window(1, z: 0),
            Self.window(2, z: 1),
            Self.window(3, z: 2, kind: .owned, ownedBy: 2),
            Self.window(4, z: 3, kind: .owned, ownedBy: 3),
            Self.window(5, z: 4, kind: .owned, ownedBy: 2),
        ])
        #expect(SeamlessPolicy.arrangement(macOrder: [1, 2, 5, 3, 4], list: list) == [1, 5, 4, 3, 2])
    }

    @Test func leavesOutWindowsThatDoNotActivateOrAreElevated() {
        let list = FakeGuestDesktop.list([
            Self.window(1, z: 0, kind: .menu, activates: false),
            Self.window(2, z: 1),
            Self.window(3, z: 2, elevated: true),
            Self.window(4, z: 3),
        ])
        #expect(SeamlessPolicy.arrangement(macOrder: [4, 1, 3, 2], list: list) == [4, 2])
        #expect(SeamlessPolicy.arrangement(macOrder: [2, 3, 1, 4], list: list) == nil)
    }

    // Windows keeps topmost windows above the rest, so asking otherwise would never settle.
    @Test func keepsTopmostWindowsAbove() {
        let list = FakeGuestDesktop.list([
            Self.window(1, z: 0, topmost: true), Self.window(2, z: 1), Self.window(3, z: 2),
        ])
        #expect(SeamlessPolicy.arrangement(macOrder: [2, 1, 3], list: list) == nil)
        #expect(SeamlessPolicy.arrangement(macOrder: [3, 2, 1], list: list) == [1, 3, 2])
    }

    // MARK: - Corners and borders

    @Test func roundsCornersAsWindowsElevenDoes() {
        var window = Self.window(1, z: 0)
        #expect(SeamlessPolicy.corners(window, scale: 2) == 8, "8 pixels at 192 DPI are 16, 8 points at 2x")
        window.dpi = 96
        #expect(SeamlessPolicy.corners(window, scale: 1) == 8)
        window.dpi = 144
        #expect(SeamlessPolicy.corners(window, scale: 1) == 12)
        window.corners = .small
        window.dpi = 192
        #expect(SeamlessPolicy.corners(window, scale: 2) == 4)
        window.corners = .square
        #expect(SeamlessPolicy.corners(window, scale: 2) == 0)
    }

    @Test func measuresBordersBetweenTheFrameAndTheOuterRectangle() {
        var window = Self.window(1, z: 0)
        #expect(SeamlessPolicy.borders(window) == PixelInsets(left: 7, top: 0, right: 7, bottom: 7))
        window.outer = Frame(left: 300, top: -100, right: 1300, bottom: 905)
        #expect(SeamlessPolicy.borders(window) == PixelInsets(left: 0, top: 64, right: 0, bottom: 5))
    }
}
