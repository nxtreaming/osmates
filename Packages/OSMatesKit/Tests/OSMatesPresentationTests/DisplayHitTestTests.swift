import CoreGraphics
import OSMatesDomain
import OSMatesPresentation
import Testing

// A drag that leaves its display's window goes on over another of the machine's display windows, or stays at the
// edge of the display it left (ADR-0226).
@Suite struct DisplayHitTestTests {
    // Display 0's 1920 x 1200 pixels shown in 960 x 600 points at the origin; display 1's 1280 x 800 in as many
    // points to its right, on another screen.
    let origin = DisplayHitTest.Target(
        display: 0, frame: CGRect(x: 0, y: 0, width: 960, height: 600), width: 1920, height: 1200)
    let other = DisplayHitTest.Target(
        display: 1, frame: CGRect(x: 1000, y: 0, width: 1280, height: 800), width: 1280, height: 800)

    @Test func staysOnItsOwnDisplayInsideIt() {
        let point = DisplayHitTest.point(at: CGPoint(x: 10, y: 590), leaving: origin, among: [origin, other])
        #expect(point == DisplayPoint(x: 20, y: 20))
    }

    @Test func goesOnOverASiblingWindow() {
        let point = DisplayHitTest.point(at: CGPoint(x: 1100, y: 700), leaving: origin, among: [origin, other])
        #expect(point == DisplayPoint(x: 100, y: 100, display: 1))
    }

    @Test func clampsToItsOwnEdgeOverNone() {
        let point = DisplayHitTest.point(at: CGPoint(x: 980, y: 300), leaving: origin, among: [origin, other])
        #expect(point == DisplayPoint(x: 1919, y: 600))
        let below = DisplayHitTest.point(at: CGPoint(x: -50, y: -50), leaving: origin, among: [other])
        #expect(below == DisplayPoint(x: 0, y: 1199))
    }
}
