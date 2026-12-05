import Testing

@testable import OSMatesDomain

// The Mac's arrangement of the screens in Full Screen on All Displays becomes the guest's layout: points on Wayland,
// points times the machine's scale on X11, y down, the top left at the origin (ADR-0226).
@Suite struct MacArrangementTests {
    static func screen(
        _ x: Double, _ y: Double, _ width: Double, _ height: Double, scale: Int = 1, housing: Double = 0
    ) -> MacScreen {
        MacScreen(
            id: "\(x),\(y)", frame: MacRect(x: x, y: y, width: width, height: height), safeAreaTop: housing,
            scale: scale)
    }

    static func places(_ arrangement: MacArrangement, _ units: DesktopLayout.Units = .logical, scale: Int = 2)
        -> [[Int]]
    {
        arrangement.places(units: units, scale: scale).map { [$0.display, $0.x, $0.y] }
    }

    @Test func placesAScreenRightOrLeftOfTheMenuBarScreen() {
        let right = MacArrangement(screens: [0: Self.screen(0, 0, 1512, 982), 1: Self.screen(1512, 0, 2560, 1440)])
        #expect(Self.places(right) == [[0, 0, 458], [1, 1512, 0]], "the taller screen's top is the layout's")
        let left = MacArrangement(screens: [0: Self.screen(0, 0, 1512, 982), 1: Self.screen(-2560, 0, 2560, 1440)])
        #expect(Self.places(left) == [[0, 2560, 458], [1, 0, 0]])
    }

    @Test func placesAScreenAboveOrBelowAndOneOffset() {
        let above = MacArrangement(screens: [0: Self.screen(0, 0, 1512, 982), 1: Self.screen(-200, 982, 1920, 1080)])
        #expect(Self.places(above) == [[0, 200, 1080], [1, 0, 0]])
        let below = MacArrangement(screens: [0: Self.screen(0, 0, 1920, 1080), 1: Self.screen(300, -900, 1440, 900)])
        #expect(Self.places(below) == [[0, 0, 0], [1, 300, 1080]])
    }

    // The fake set of the full-screen guest check: a Retina menu bar screen, one right, one above, a portrait one left.
    @Test func placesFourScreensAsTheGuestCheckHasThem() {
        let arrangement = MacArrangement(screens: [
            0: Self.screen(0, 0, 1512, 982, scale: 2), 1: Self.screen(-1080, -500, 1080, 1920),
            2: Self.screen(0, 982, 1920, 1080), 3: Self.screen(1512, 0, 2560, 1440),
        ])
        #expect(Self.places(arrangement) == [[0, 1080, 1080], [1, 0, 642], [2, 1080, 0], [3, 2592, 622]])
        #expect(
            Self.places(arrangement, .pixels, scale: 2) == [
                [0, 2160, 2160], [1, 0, 1284], [2, 2160, 0], [3, 5184, 1244],
            ],
            "X11's one scale keeps every edge together")
        #expect(Self.places(arrangement, .pixels, scale: 1) == Self.places(arrangement, .logical))
    }

    // Two 5K screens at 2: a display takes at most 4088 pixels, 2044 points, so the right one starts where the left one
    // ends; likewise one below a display shorter than its screen.
    @Test func startsADisplaySmallerThanItsScreenAgainstItsNeighbour() {
        let side = MacArrangement(screens: [
            0: Self.screen(0, 0, 2560, 1388, scale: 2), 1: Self.screen(-2560, 0, 2560, 1388, scale: 2),
        ])
        let capped: [Int: MacArrangement.Size] = [0: (2044, 1108), 1: (2044, 1108)]
        #expect(Self.places(side) == [[0, 2560, 0], [1, 0, 0]])
        #expect(
            side.places(units: .logical, scale: 2, sizes: capped).map { [$0.display, $0.x, $0.y] } == [
                [0, 2044, 0], [1, 0, 0],
            ])
        let stacked = MacArrangement(screens: [
            0: Self.screen(0, 0, 2560, 1388, scale: 2), 1: Self.screen(0, 1388, 2560, 1388, scale: 2),
        ])
        #expect(
            stacked.places(units: .logical, scale: 2, sizes: capped).map { [$0.display, $0.x, $0.y] } == [
                [0, 0, 1108], [1, 0, 0],
            ])
    }

    @Test func startsADisplayBelowTheCameraHousing() {
        let arrangement = MacArrangement(screens: [
            0: Self.screen(0, 0, 1512, 982, scale: 2, housing: 32), 1: Self.screen(1512, 0, 1512, 982),
        ])
        #expect(Self.places(arrangement) == [[0, 0, 32], [1, 1512, 0]])
        #expect(Self.screen(0, 0, 1512, 982, housing: 32).fullScreenArea.height == 950)
    }

    @Test func takesNoMoreThanItsDisplays() {
        #expect(MacArrangement(screens: [:]).places(units: .logical, scale: 1).isEmpty)
        let screens = (0..<6).map { Self.screen(Double($0) * 1000, 0, 1000, 800) }
        let arrangement = MacArrangement(
            screens: Dictionary(uniqueKeysWithValues: ScreenOrder.order(screens).enumerated().map { ($0, $1) }))
        #expect(arrangement.places(units: .logical, scale: 1).count == 4)
    }

    @Test func judgesAReportByWhereItsDisplaysAreToEachOther() {
        let arrangement = MacArrangement(screens: [
            0: Self.screen(0, 0, 1512, 982, scale: 2), 1: Self.screen(1512, 0, 2560, 1440),
        ])
        func layout(_ second: (Int, Int), first: (Int, Int) = (0, 458)) -> DesktopLayout {
            DesktopLayout(
                desktop: "hyprland", units: .logical,
                displays: [
                    DesktopLayout.Display(
                        display: 0, connector: "Virtual-1", x: first.0, y: first.1, width: 1512, height: 982),
                    DesktopLayout.Display(
                        display: 1, connector: "Virtual-2", x: second.0, y: second.1, width: 2560, height: 1440),
                ])
        }
        #expect(arrangement.isApplied(in: layout((1512, 0)), scale: 2))
        #expect(arrangement.isApplied(in: layout((2536, 0), first: (1024, 458)), scale: 2), "moved together")
        #expect(arrangement.isApplied(in: layout((1513, 1)), scale: 2), "within a pixel")
        #expect(!arrangement.isApplied(in: layout((1512, 458)), scale: 2))
    }
}
