import OSMatesDomain

// The coordinates of a call: display pixels, pixels of a scaled screenshot, or a 0 to 999 grid, of the size the display
// shows (ADR-0044). Points go to display pixels, and boxes and positions come back from them.
struct CoordinateSpace {
    let width: Int
    let height: Int
    private let scaleX: Double
    private let scaleY: Double
    let name: String

    init(_ arguments: [String: JSONValue], width: Int, height: Int) throws {
        self.width = width
        self.height = height
        name = arguments["coordinate_space"]?.stringValue ?? "display"
        switch name {
        case "display":
            (scaleX, scaleY) = (1, 1)
        case "screenshot":
            guard let width = arguments["screenshot_width"]?.intValue, width > 0 else {
                throw ToolError("coordinate_space screenshot needs screenshot_width.")
            }
            let scale = Double(self.width) / Double(width)
            (scaleX, scaleY) = (scale, scale)
        case "normalized_1000":
            (scaleX, scaleY) = (Double(width) / 1000, Double(height) / 1000)
        default:
            throw ToolError("coordinate_space must be display, screenshot or normalized_1000.")
        }
    }

    func displayPoint(x: Double, y: Double) -> DisplayPoint {
        DisplayPoint(x: Int((x * scaleX).rounded(.down)), y: Int((y * scaleY).rounded(.down)))
    }

    var center: DisplayPoint {
        DisplayPoint(x: width / 2, y: height / 2)
    }

    // The call's coordinates of a display point.
    func coordinates(of point: DisplayPoint) -> (x: Int, y: Int) {
        (Int((Double(point.x) / scaleX).rounded(.down)), Int((Double(point.y) / scaleY).rounded(.down)))
    }

    func displayRegion(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) throws -> DisplayRegion {
        let start = displayPoint(x: min(x0, x1), y: min(y0, y1))
        let end = displayPoint(x: max(x0, x1), y: max(y0, y1))
        let region = DisplayRegion(
            x: max(0, start.x), y: max(0, start.y), width: min(end.x, width) - max(0, start.x),
            height: min(end.y, height) - max(0, start.y))
        guard region.width >= 8, region.height >= 8 else {
            throw ToolError("The region must cover at least 8 by 8 display pixels inside the display.")
        }
        return region
    }
}
