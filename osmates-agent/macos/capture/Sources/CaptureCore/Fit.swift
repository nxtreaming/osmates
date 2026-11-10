extension Size {
    // What the stream sends for a display mode: the mode itself when it is within `maximumPixels` with even sides,
    // else the mode scaled down with its aspect into `maximumPixels`, each side even and smaller than the mode's, as
    // the host's CaptureStream takes it. Nil for a mode the host takes at no size.
    public func fitted(into maximumPixels: Int) -> Size? {
        guard Wire.sides.contains(width), Wire.sides.contains(height) else { return nil }
        if pixels <= maximumPixels, width.isMultiple(of: 2), height.isMultiple(of: 2) { return self }
        let scale = min(1, (Double(maximumPixels) / Double(pixels)).squareRoot())
        var fitted = Size(width: Self.even(Double(width) * scale), height: Self.even(Double(height) * scale))
        if fitted.width >= width { fitted.width -= 2 }
        if fitted.height >= height { fitted.height -= 2 }
        while fitted.pixels > maximumPixels {
            fitted = Size(
                width: fitted.width - 2, height: Self.even(Double(fitted.width - 2) * Double(height) / Double(width)))
        }
        guard Wire.sides.contains(fitted.width), Wire.sides.contains(fitted.height) else { return nil }
        return fitted
    }

    private static func even(_ value: Double) -> Int {
        Int(value.rounded(.down)) & ~1
    }
}
