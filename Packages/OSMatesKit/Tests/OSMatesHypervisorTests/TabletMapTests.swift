import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// The USB tablet's place of a display's pixel: through the agent's layout on every display, through the engine's guess
// on display 0 alone, and the whole tablet without either (ADR-0226).
@Suite struct TabletMapTests {
    static let row = DesktopLayout(
        desktop: "x11", units: .pixels,
        displays: [
            DesktopLayout.Display(display: 0, connector: "Virtual-1", x: 0, y: 0, width: 1920, height: 1200),
            DesktopLayout.Display(display: 1, connector: "Virtual-2", x: 1920, y: 0, width: 1280, height: 800),
        ])
    static let sizes: [Int: (width: Int, height: Int)] = [0: (1920, 1200), 1: (1280, 800)]

    @Test func withoutALayoutDisplay0IsTheWholeTablet() throws {
        let map = TabletMap(width: 1920, height: 1200)
        try map.check(DisplayPoint(x: 1919, y: 1199))
        let place = map.tablet(DisplayPoint(x: 1919, y: 1199))
        #expect([place.x, place.y] == [32758, 32753])
        #expect(throws: InputError.displayNotShown(1)) { try map.check(DisplayPoint(x: 0, y: 0, display: 1)) }
    }

    // Display 0's pixels land in its part of the desktop, which its own size alone put across the whole tablet.
    @Test func theGuessPlacesDisplay0AndRefusesTheOthers() throws {
        let map = TabletMap(sizes: Self.sizes, layout: Self.row, takesEveryDisplay: false)
        try map.check(DisplayPoint(x: 1919, y: 0))
        #expect(map.tablet(DisplayPoint(x: 1919, y: 0)).x == UInt16((1919.5 / 3200 * 32767).rounded()))
        #expect(throws: InputError.displayLayoutUnknown(1)) { try map.check(DisplayPoint(x: 0, y: 0, display: 1)) }
    }

    @Test func theAgentsLayoutTakesEveryDisplay() throws {
        let map = TabletMap(sizes: Self.sizes, layout: Self.row, takesEveryDisplay: true)
        try map.check(DisplayPoint(x: 0, y: 0, display: 1))
        #expect(map.tablet(DisplayPoint(x: 0, y: 0, display: 1)).x == UInt16((1920.5 / 3200 * 32767).rounded()))
        #expect(
            throws: InputError.pointOutsideDisplay(DisplayPoint(x: 1280, y: 0, display: 1), width: 1280, height: 800)
        ) {
            try map.check(DisplayPoint(x: 1280, y: 0, display: 1))
        }
    }
}
