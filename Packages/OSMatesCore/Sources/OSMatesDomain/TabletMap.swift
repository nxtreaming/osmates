import Foundation

// Where a display's pixel lands on the one absolute tablet, the engine's USB tablet or the guest agent's uinput one,
// which every Linux desktop spreads over the bounding box of its outputs: through the agent's layout, or the device's
// guess before it, which only display 0 goes by (ADR-0226). Without a layout display 0 is the whole tablet, as while
// the firmware draws.
public struct TabletMap: Sendable {
    // Each display's current size, which its points are in; a display the machine does not show has none.
    public let sizes: [Int: (width: Int, height: Int)]
    public let layout: DesktopLayout?
    // The agent reported the layout, so every display in it takes the pointer.
    public let takesEveryDisplay: Bool

    public init(sizes: [Int: (width: Int, height: Int)], layout: DesktopLayout?, takesEveryDisplay: Bool) {
        self.sizes = sizes
        self.layout = layout
        self.takesEveryDisplay = takesEveryDisplay
    }

    // Display 0 alone, of `width` by `height`.
    public init(width: Int, height: Int) {
        self.init(sizes: [0: (width, height)], layout: nil, takesEveryDisplay: false)
    }

    public func check(_ point: DisplayPoint) throws {
        guard let size = sizes[point.display] else { throw InputError.displayNotShown(point.display) }
        guard (0..<size.width).contains(point.x), (0..<size.height).contains(point.y) else {
            throw InputError.pointOutsideDisplay(point, width: size.width, height: size.height)
        }
        guard point.display == 0 || (takesEveryDisplay && layout?.display(point.display) != nil) else {
            throw InputError.displayLayoutUnknown(point.display)
        }
    }

    // The tablet's place of a point `check` passed.
    public func tablet(_ point: DisplayPoint) -> (x: UInt16, y: UInt16) {
        let size = sizes[point.display] ?? (1, 1)
        if let layout, let place = layout.tabletPoint(of: point, pixels: size) {
            return (UInt16(place.x), UInt16(place.y))
        }
        let whole = DesktopLayout(
            desktop: DesktopLayout.deviceDesktop, units: .pixels,
            displays: [
                DesktopLayout.Display(
                    display: point.display, connector: "Virtual-1", x: 0, y: 0, width: max(size.width, 1),
                    height: max(size.height, 1))
            ])
        let place = whole.tabletPoint(of: point, pixels: size) ?? (0, 0)
        return (UInt16(place.x), UInt16(place.y))
    }
}
