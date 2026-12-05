import Foundation

// The Mac's arrangement of the screens a machine's displays fill in Full Screen on All Displays, as the places the host
// asks the guest's desktop for: each display where its screen is, below the camera housing, y down, the layout's top
// left at the origin. A desktop that lays out in logical pixels takes points, as each display's scale is its screen's;
// one that lays out in pixels, as X11 does, takes points times the machine's one scale, so that every edge still meets.
// A display smaller than its screen, as one past the largest size the guest takes, starts where its neighbour on the
// left or above ends, so that displays whose screens touch still touch (ADR-0226).
public struct MacArrangement: Hashable, Sendable {
    public typealias Size = (width: Int, height: Int)

    // Each display's screen, by index from 0.
    public var screens: [Int: MacScreen]

    public init(screens: [Int: MacScreen]) {
        self.screens = screens
    }

    // `sizes` gives each display's size in the layout's units as the desktop reports it; without one, a display is its
    // screen's size.
    public func places(units: DesktopLayout.Units, scale: Int, sizes: [Int: Size] = [:]) -> [DesktopPlace] {
        let areas = screens.mapValues(\.fullScreenArea)
        guard let top = areas.values.map(\.maxY).max(), let left = areas.values.map(\.x).min() else { return [] }
        let factor = units == .pixels ? Double(max(scale, 1)) : 1
        // The screens from the layout's top left, y down, in points.
        let boxes = areas.mapValues { MacRect(x: $0.x - left, y: top - $0.maxY, width: $0.width, height: $0.height) }
        func size(_ display: Int) -> (width: Double, height: Double) {
            if let size = sizes[display] { return (Double(size.width), Double(size.height)) }
            let box = boxes[display] ?? MacRect(x: 0, y: 0, width: 0, height: 0)
            return (box.width * factor, box.height * factor)
        }
        var xs = boxes.mapValues { $0.x * factor }
        var ys = boxes.mapValues { $0.y * factor }
        for (display, box) in boxes.sorted(by: { $0.value.x < $1.value.x }) {
            let before = boxes.filter { other, area in
                other != display && abs(area.maxX - box.x) < 0.5 && area.y < box.maxY && box.y < area.maxY
            }
            if let end = before.keys.compactMap({ other in xs[other].map { $0 + size(other).width } }).max() {
                xs[display] = end
            }
        }
        for (display, box) in boxes.sorted(by: { $0.value.y < $1.value.y }) {
            let above = boxes.filter { other, area in
                other != display && abs(area.maxY - box.y) < 0.5 && area.x < box.maxX && box.x < area.maxX
            }
            if let end = above.keys.compactMap({ other in ys[other].map { $0 + size(other).height } }).max() {
                ys[display] = end
            }
        }
        let originX = xs.values.min() ?? 0
        let originY = ys.values.min() ?? 0
        return boxes.keys.sorted().map { display in
            DesktopPlace(
                display: display, x: Int(((xs[display] ?? 0) - originX).rounded()),
                y: Int(((ys[display] ?? 0) - originY).rounded()))
        }
    }

    // Whether the desktop shows the displays it lists at these places relative to each other, at the sizes it shows
    // them: the agent and the desktop may move the whole layout, as for an output on no display.
    public func isApplied(in layout: DesktopLayout, scale: Int) -> Bool {
        let shown = places(units: layout.units, scale: scale, sizes: layout.sizes).compactMap { place in
            layout.display(place.display).map { (place: place, display: $0) }
        }
        guard let first = shown.first else { return true }
        let offset = (x: first.display.x - first.place.x, y: first.display.y - first.place.y)
        return shown.allSatisfy {
            abs($0.display.x - $0.place.x - offset.x) <= 1 && abs($0.display.y - $0.place.y - offset.y) <= 1
        }
    }
}

extension DesktopLayout {
    // Each display's size in the layout's units.
    public var sizes: [Int: MacArrangement.Size] {
        Dictionary(displays.map { ($0.display, ($0.width, $0.height)) }, uniquingKeysWith: { first, _ in first })
    }
}
