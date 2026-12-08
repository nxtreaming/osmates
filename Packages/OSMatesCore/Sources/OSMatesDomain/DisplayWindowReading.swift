import Foundation

// The worker's log line of what a machine window shows of its display, which the release soak reads (ADR-0245).
public struct DisplayWindowReading: Hashable, Sendable, CustomStringConvertible {
    public var width: Double
    public var height: Double
    public var screenScale: Int
    public var shown: DisplaySpec

    public init(width: Double, height: Double, screenScale: Int, shown: DisplaySpec) {
        self.width = width
        self.height = height
        self.screenScale = screenScale
        self.shown = shown
    }

    public var description: String {
        "Machine window: \(Self.points(width)) x \(Self.points(height)) points on a screen at scale \(screenScale), "
            + "showing \(shown.width) x \(shown.height) pixels at scale \(shown.scale)"
    }

    public init?(line: some StringProtocol) {
        let pattern =
            /Machine window: ([0-9.]+) x ([0-9.]+) points on a screen at scale (\d+), showing (\d+) x (\d+) pixels at scale (\d+)/
        guard let match = String(line).firstMatch(of: pattern),
            let width = Double(match.output.1), let height = Double(match.output.2),
            let screenScale = Int(match.output.3), let shownWidth = Int(match.output.4),
            let shownHeight = Int(match.output.5), let scale = Int(match.output.6)
        else { return nil }
        self.init(
            width: width, height: height, screenScale: screenScale,
            shown: DisplaySpec(width: shownWidth, height: shownHeight, scale: scale))
    }

    // Window sizes are whole points of the backing store, so at most one decimal.
    private static func points(_ value: Double) -> String {
        let tenths = (value * 10).rounded()
        return tenths.truncatingRemainder(dividingBy: 10) == 0
            ? String(Int(tenths / 10)) : String(format: "%.1f", tenths / 10)
    }
}
