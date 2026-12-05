import Foundation

// The Mac's arrangement of the screens a machine's displays fill in Full Screen on All Displays, as the places the host
// asks the guest's desktop for: each display where its screen is, below the camera housing, y down, the layout's top
// left at the origin. A desktop that lays out in logical pixels takes points, as each display's scale is its screen's;
// one that lays out in pixels, as X11 does, takes points times the machine's one scale, so that every edge still meets
// (ADR-0226).
public struct MacArrangement: Hashable, Sendable {
    // Each display's screen, by index from 0.
    public var screens: [Int: MacScreen]

    public init(screens: [Int: MacScreen]) {
        self.screens = screens
    }

    public func places(units: DesktopLayout.Units, scale: Int) -> [DesktopPlace] {
        let areas = screens.mapValues(\.fullScreenArea)
        guard let top = areas.values.map(\.maxY).max(), let left = areas.values.map(\.x).min() else { return [] }
        let factor = units == .pixels ? Double(max(scale, 1)) : 1
        return areas.keys.sorted().compactMap { display in
            guard let area = areas[display] else { return nil }
            return DesktopPlace(
                display: display, x: Int(((area.x - left) * factor).rounded()),
                y: Int(((top - area.maxY) * factor).rounded()))
        }
    }

    // Whether the desktop shows the displays it lists at these places relative to each other: the agent and the
    // desktop may move the whole layout, as for an output on no display.
    public func isApplied(in layout: DesktopLayout, scale: Int) -> Bool {
        let shown = places(units: layout.units, scale: scale).compactMap { place in
            layout.display(place.display).map { (place: place, display: $0) }
        }
        guard let first = shown.first else { return true }
        let offset = (x: first.display.x - first.place.x, y: first.display.y - first.place.y)
        return shown.allSatisfy {
            abs($0.display.x - $0.place.x - offset.x) <= 1 && abs($0.display.y - $0.place.y - offset.y) <= 1
        }
    }
}
