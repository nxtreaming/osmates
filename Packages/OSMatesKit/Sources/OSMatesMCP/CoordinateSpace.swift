import OSMatesDomain

// The coordinates of a call: display pixels, pixels of a scaled screenshot, or a 0 to 999 grid, of the size the display
// shows (ADR-0044). Points go to display pixels, and boxes and positions come back from them.
struct CoordinateSpace {
    // What the call asks for, read before the call does anything, when the display's size may not be known yet.
    enum Kind {
        case display
        case screenshot(width: Int)
        case normalized1000

        init(_ arguments: [String: JSONValue]) throws {
            switch arguments["coordinate_space"]?.stringValue ?? "display" {
            case "display":
                self = .display
            case "screenshot":
                guard let width = arguments["screenshot_width"]?.intValue, width > 0 else {
                    throw ToolError("coordinate_space screenshot needs screenshot_width.")
                }
                self = .screenshot(width: width)
            case "normalized_1000":
                self = .normalized1000
            default:
                throw ToolError("coordinate_space must be display, screenshot or normalized_1000.")
            }
        }

        var name: String {
            switch self {
            case .display: "display"
            case .screenshot: "screenshot"
            case .normalized1000: "normalized_1000"
            }
        }

        // In this order in tools/list.
        static let names = [Kind.display, .screenshot(width: 1), .normalized1000].map(\.name)
    }

    let width: Int
    let height: Int
    private let scaleX: Double
    private let scaleY: Double
    let name: String

    init(_ kind: Kind, width: Int, height: Int) {
        self.width = width
        self.height = height
        name = kind.name
        switch kind {
        case .display:
            (scaleX, scaleY) = (1, 1)
        case .screenshot(let shown):
            let scale = Double(width) / Double(shown)
            (scaleX, scaleY) = (scale, scale)
        case .normalized1000:
            (scaleX, scaleY) = (Double(width) / 1000, Double(height) / 1000)
        }
    }

    struct Corners {
        let x0: Double
        let y0: Double
        let x1: Double
        let y1: Double

        init?(_ values: [Double]) {
            guard values.count == 4 else { return nil }
            (x0, y0, x1, y1) = (values[0], values[1], values[2], values[3])
        }
    }

    static func corners(_ arguments: [String: JSONValue]) throws -> Corners? {
        guard let values = arguments["region"]?.arrayValue?.compactMap(\.numberValue) else { return nil }
        guard let corners = Corners(values) else { throw ToolError("region is [x0, y0, x1, y1].") }
        return corners
    }

    // Past the display is the guest's to clip; past this no display reaches, and Int would trap.
    static let farthest = 1e9

    func displayPoint(x: Double, y: Double) throws -> DisplayPoint {
        let (x, y) = (x * scaleX, y * scaleY)
        guard abs(x) < Self.farthest, abs(y) < Self.farthest else {
            throw ToolError("A coordinate is a number of display pixels below 1000000000.")
        }
        return DisplayPoint(x: Int(x.rounded(.down)), y: Int(y.rounded(.down)))
    }

    var center: DisplayPoint {
        DisplayPoint(x: width / 2, y: height / 2)
    }

    // The call's coordinates of a display point.
    func coordinates(of point: DisplayPoint) -> (x: Int, y: Int) {
        (Int((Double(point.x) / scaleX).rounded(.down)), Int((Double(point.y) / scaleY).rounded(.down)))
    }

    func displayRegion(_ corners: Corners) throws -> DisplayRegion {
        let (x0, y0, x1, y1) = (corners.x0, corners.y0, corners.x1, corners.y1)
        let start = try displayPoint(x: min(x0, x1), y: min(y0, y1))
        let end = try displayPoint(x: max(x0, x1), y: max(y0, y1))
        let region = DisplayRegion(
            x: max(0, start.x), y: max(0, start.y), width: min(end.x, width) - max(0, start.x),
            height: min(end.y, height) - max(0, start.y))
        guard region.width >= 8, region.height >= 8 else {
            throw ToolError("The region must cover at least 8 by 8 display pixels inside the display.")
        }
        return region
    }
}
