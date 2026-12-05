import Foundation

// A rectangle of the Mac's screens in Cocoa points, y up, the menu bar screen's bottom left at the origin.
public struct MacRect: Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
}

// One of the Mac's screens as Full Screen on All Displays reads it (ADR-0226).
public struct MacScreen: Hashable, Sendable {
    // The screen's UUID, which stays as it is unplugged and plugged in again.
    public var id: String
    public var frame: MacRect
    public var visibleFrame: MacRect
    // The camera housing's height at the top, which a full-screen window stays below.
    public var safeAreaTop: Double
    public var scale: Int

    public init(id: String, frame: MacRect, visibleFrame: MacRect? = nil, safeAreaTop: Double = 0, scale: Int = 1) {
        self.id = id
        self.frame = frame
        self.visibleFrame = visibleFrame ?? frame
        self.safeAreaTop = safeAreaTop
        self.scale = scale
    }

    // What a window in full screen covers.
    public var fullScreenArea: MacRect {
        MacRect(x: frame.x, y: frame.y, width: frame.width, height: max(0, frame.height - safeAreaTop))
    }
}

extension MacScreen {
    // A Debug worker's TestScreens: `x,y,WxH@scale` in points, the menu bar screen first, separated by spaces; each
    // screen's id is its text, so a screen left in a changed list stays the same screen. Nil for anything else.
    public static func parse(test value: String) -> [MacScreen]? {
        let fields = value.split(whereSeparator: \.isWhitespace)
        guard !fields.isEmpty else { return nil }
        var screens: [MacScreen] = []
        for field in fields {
            let place = field.split(separator: ",", maxSplits: 2)
            guard place.count == 3, let x = Double(place[0]), let y = Double(place[1]) else { return nil }
            let sized = place[2].split(separator: "@")
            let sides = sized.first?.split(separator: "x") ?? []
            guard sized.count <= 2, sides.count == 2, let width = Double(sides[0]), let height = Double(sides[1]),
                width > 0, height > 0
            else { return nil }
            let scale = sized.count == 2 ? Int(sized[1]) : 1
            guard let scale, DisplaySpec.scales.contains(scale) else { return nil }
            screens.append(
                MacScreen(
                    id: "test-screen \(field)", frame: MacRect(x: x, y: y, width: width, height: height),
                    scale: scale))
        }
        return screens
    }
}
