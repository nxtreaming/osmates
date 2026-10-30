import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// The wheel's notches from the Mac's scrolling and pinching, in whole units of the guest's wheel (ADR-0113). AppKit's
// deltas move the content: up is positive, and turns the wheel up, which is negative.
@Suite struct ScrollAccumulatorTests {
    static let fine = USBInput.WheelResolution(vertical: 120, horizontal: 120)

    // A Retina window showing Windows at scale 2 one guest pixel to a backing pixel: 2 pixels a point.
    static func add(
        _ wheel: inout ScrollAccumulator, x: Double = 0, y: Double, isPrecise: Bool = true, begins: Bool = false,
        pixelsPerPoint: Double = 2, scale: Int = 2, resolution: USBInput.WheelResolution = .whole
    ) -> [Double] {
        let notches = wheel.add(
            deltaX: x, deltaY: y, isPrecise: isPrecise, beginsGesture: begins, pixelsPerPoint: pixelsPerPoint,
            scale: scale, resolution: resolution)
        return [notches.x, notches.y]
    }

    @Test func wheelLinesAreNotches() {
        var wheel = ScrollAccumulator()
        #expect(Self.add(&wheel, y: 1, isPrecise: false) == [0, -1], "a line up")
        #expect(Self.add(&wheel, y: -3, isPrecise: false) == [0, 3], "three lines down")
        #expect(Self.add(&wheel, y: 0.4, isPrecise: false) == [0, 0])
        #expect(Self.add(&wheel, y: 0.7, isPrecise: false) == [0, -1], "parts of a line add up")
    }

    @Test func preciseDeltasFollowTheGuestsPixels() {
        var scale2 = ScrollAccumulator()
        #expect(Self.add(&scale2, y: -100) == [0, 1], "100 points are a notch at scale 2 in a Retina window")
        var halfSize = ScrollAccumulator()
        #expect(Self.add(&halfSize, y: -50, pixelsPerPoint: 4) == [0, 1], "a window shown at half the size")
        var scale1 = ScrollAccumulator()
        #expect(Self.add(&scale1, y: -50, scale: 1) == [0, 1])
    }

    @Test func partsWaitForAWholeUnit() {
        var wheel = ScrollAccumulator()
        #expect(Self.add(&wheel, y: -60) == [0, 0])
        #expect(Self.add(&wheel, y: -40) == [0, 1])
    }

    // One point is 1.2 units at x120: one goes, and 0.2 waits.
    @Test func unitsAtTheGuestsResolution() {
        var wheel = ScrollAccumulator()
        #expect(Self.add(&wheel, y: -1, resolution: Self.fine) == [0, 1.0 / 120])
        #expect(Self.add(&wheel, y: -4, resolution: Self.fine) == [0, 5.0 / 120], "4.8 and the 0.2 that waited")
        let total = (0..<100).reduce(0.0) { sum, _ in sum + Self.add(&wheel, y: -1, resolution: Self.fine)[1] }
        #expect(abs(total - 1) < 1e-6, "100 points are a notch, \(total)")
    }

    @Test func contentDirectionTurnsTheWheelTheOtherWay() {
        var wheel = ScrollAccumulator()
        #expect(Self.add(&wheel, x: 100, y: 100) == [-1, -1], "content moving right and down scrolls left and up")
        #expect(Self.add(&wheel, x: -100, y: -100) == [1, 1])
    }

    // Momentum has no phase of its own here: its points add as the fingers' did.
    @Test func momentumScrolls() {
        var wheel = ScrollAccumulator()
        _ = Self.add(&wheel, y: -60, begins: true, resolution: Self.fine)
        let momentum = Self.add(&wheel, y: -30, resolution: Self.fine)
        #expect(momentum == [0, 36.0 / 120])
    }

    @Test func aNewGestureDropsTheCarry() {
        var wheel = ScrollAccumulator()
        #expect(Self.add(&wheel, y: -60) == [0, 0])
        #expect(Self.add(&wheel, y: -60, begins: true) == [0, 0], "the 60 before are gone")
        #expect(Self.add(&wheel, y: -40) == [0, 1])
    }

    @Test func eachAxisKeepsItsOwnResolution() {
        var wheel = ScrollAccumulator()
        let resolution = USBInput.WheelResolution(vertical: 120, horizontal: 1)
        #expect(Self.add(&wheel, x: -50, y: -50, resolution: resolution) == [0, 0.5])
        #expect(Self.add(&wheel, x: -50, y: 0, resolution: resolution) == [1, 0])
    }

    @Test func pinchingOutZoomsIn() {
        var zoom = ScrollAccumulator()
        #expect(zoom.zoom(magnification: 0.2, beginsGesture: true, resolution: .whole) == -1)
        #expect(zoom.zoom(magnification: -0.4, beginsGesture: false, resolution: .whole) == 2)
    }

    @Test func pinchPartsCarry() {
        var zoom = ScrollAccumulator()
        #expect(zoom.zoom(magnification: 0.1, beginsGesture: true, resolution: .whole) == 0)
        #expect(zoom.zoom(magnification: 0.1, beginsGesture: false, resolution: .whole) == -1)
        #expect(zoom.zoom(magnification: 0.01, beginsGesture: false, resolution: Self.fine) == -6.0 / 120)
        #expect(zoom.zoom(magnification: 0.1, beginsGesture: true, resolution: .whole) == 0, "a new pinch")
    }
}
