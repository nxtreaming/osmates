import OSMatesDomain

// The wheel's notches from the Mac's scrolling and pinching, in whole units of the guest's wheel, the rest carried
// (ADR-0113). A mouse wheel's line is a notch; a trackpad's points become guest pixels at the view's ratio, and a
// notch is `InputAction.pixelsPerNotch` guest pixels at the guest's scale 1. AppKit's deltas move the content, so the
// wheel turns the other way.
struct ScrollAccumulator {
    // Notches of the vertical wheel a unit of magnification turns; pinching out zooms in.
    static let notchesPerMagnification = 5.0
    private var x = 0.0
    private var y = 0.0
    private var zoomed = 0.0

    mutating func add(
        deltaX: Double, deltaY: Double, isPrecise: Bool, beginsGesture: Bool, pixelsPerPoint: Double, scale: Int,
        resolution: USBInput.WheelResolution
    ) -> (x: Double, y: Double) {
        if beginsGesture {
            (x, y) = (0, 0)
        }
        let notchesPerDelta = isPrecise ? pixelsPerPoint / (InputAction.pixelsPerNotch * Double(max(scale, 1))) : 1
        x -= deltaX * notchesPerDelta
        y -= deltaY * notchesPerDelta
        return (Self.cut(&x, resolution.horizontal), Self.cut(&y, resolution.vertical))
    }

    mutating func zoom(magnification: Double, beginsGesture: Bool, resolution: USBInput.WheelResolution) -> Double {
        if beginsGesture {
            zoomed = 0
        }
        zoomed -= magnification * Self.notchesPerMagnification
        return Self.cut(&zoomed, resolution.vertical)
    }

    // The whole units of `multiplier` in the value leave it, as notches.
    private static func cut(_ value: inout Double, _ multiplier: Int) -> Double {
        let units = value * Double(multiplier)
        let nearest = units.rounded()
        let whole = abs(units - nearest) < 1e-9 ? nearest : units.rounded(.towardZero)
        value = (units - whole) / Double(multiplier)
        return whole / Double(multiplier)
    }
}
