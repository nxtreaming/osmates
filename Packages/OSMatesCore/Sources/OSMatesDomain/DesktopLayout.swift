import Foundation

// Where each of a machine's displays sits on the guest's desktop, in the space the desktop spreads an unmapped
// absolute pointer over: logical pixels on Wayland, root pixels on X11. The guest agent reports it, matching each output
// to its port by the serial number in the port's EDID; before a report the engine guesses it from its scanouts
// (ADR-0226).
public struct DesktopLayout: Codable, Hashable, Sendable {
    public enum Units: String, Codable, Hashable, Sendable, CaseIterable {
        case logical
        case pixels
    }

    // As Wayland's `wl_output` transform: quarter turns counter-clockwise, then flipped about the vertical axis.
    public enum Transform: Int, Codable, Hashable, Sendable, CaseIterable {
        case normal = 0
        case rotated90 = 1
        case rotated180 = 2
        case rotated270 = 3
        case flipped = 4
        case flipped90 = 5
        case flipped180 = 6
        case flipped270 = 7

        // A quarter turn swaps the output's sides.
        public var swapsSides: Bool {
            rawValue % 2 == 1
        }

        // The place on the output, each axis from 0 to 1, of a place on the display's framebuffer, as wlroots'
        // `wlr_box_transform` takes the output to its buffer.
        func output(ofBuffer u: Double, _ v: Double) -> (Double, Double) {
            switch self {
            case .normal: (u, v)
            case .rotated90: (v, 1 - u)
            case .rotated180: (1 - u, 1 - v)
            case .rotated270: (1 - v, u)
            case .flipped: (1 - u, v)
            case .flipped90: (v, u)
            case .flipped180: (u, 1 - v)
            case .flipped270: (1 - v, 1 - u)
            }
        }

        func buffer(ofOutput a: Double, _ b: Double) -> (Double, Double) {
            switch self {
            case .normal: (a, b)
            case .rotated90: (1 - b, a)
            case .rotated180: (1 - a, 1 - b)
            case .rotated270: (b, 1 - a)
            case .flipped: (1 - a, b)
            case .flipped90: (b, a)
            case .flipped180: (a, 1 - b)
            case .flipped270: (1 - b, 1 - a)
            }
        }
    }

    // One output of the desktop on one of the machine's displays. A mirrored pair lists both at one rectangle.
    public struct Display: Codable, Hashable, Sendable {
        public var display: Int
        // The kernel's connector, such as Virtual-1, which the desktop names it by.
        public var connector: String
        public var x: Int
        public var y: Int
        public var width: Int
        public var height: Int
        public var scale: Double
        public var transform: Transform
        public var primary: Bool

        public init(
            display: Int, connector: String, x: Int, y: Int, width: Int, height: Int, scale: Double = 1,
            transform: Transform = .normal, primary: Bool = false
        ) {
            self.display = display
            self.connector = connector
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.scale = scale
            self.transform = transform
            self.primary = primary
        }

        public var right: Int { x + width }
        public var bottom: Int { y + height }

        public func overlaps(_ other: Display) -> Bool {
            x < other.right && other.x < right && y < other.bottom && other.y < bottom
        }
    }

    // An output of the desktop on none of the machine's displays, which it spreads the pointer over all the same, such
    // as the firmware's framebuffer that Hyprland lists beside the GPU's outputs.
    public struct Area: Codable, Hashable, Sendable {
        public var x: Int
        public var y: Int
        public var width: Int
        public var height: Int

        public init(x: Int, y: Int, width: Int, height: Int) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        public var right: Int { x + width }
        public var bottom: Int { y + height }
    }

    // Grows with each change the agent sees in a run of it.
    public var generation: UInt64
    // The desktop the agent read it from, such as x11, gnome, plasma or hyprland; `device` for the engine's guess.
    public var desktop: String
    public var units: Units
    public var displays: [Display]
    public var others: [Area]

    public init(generation: UInt64 = 0, desktop: String, units: Units, displays: [Display], others: [Area] = []) {
        self.generation = generation
        self.desktop = desktop
        self.units = units
        self.displays = displays
        self.others = others
    }

    enum CodingKeys: String, CodingKey {
        case generation, desktop, units, displays, others
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        generation = try values.decode(UInt64.self, forKey: .generation)
        desktop = try values.decode(String.self, forKey: .desktop)
        units = try values.decode(Units.self, forKey: .units)
        displays = try values.decode([Display].self, forKey: .displays)
        others = try values.decodeIfPresent([Area].self, forKey: .others) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(generation, forKey: .generation)
        try values.encode(desktop, forKey: .desktop)
        try values.encode(units, forKey: .units)
        try values.encode(displays, forKey: .displays)
        if !others.isEmpty {
            try values.encode(others, forKey: .others)
        }
    }

    public static let deviceDesktop = "device"
    // The tablet's range on each axis, the USB tablet's and the agent's uinput tablet's alike.
    public static let tabletRange = 0...32767
    // How far from the origin a report may place an output.
    public static let coordinateRange = -65535...65535
    static let largestScale = 8.0
    static let longestName = 64
    static let mostOthers = 8

    public func display(_ index: Int) -> Display? {
        displays.first { $0.display == index }
    }

    // Every output's rectangle together, the others' included, as the desktop spreads the tablet over them.
    public var bounds: (x: Int, y: Int, width: Int, height: Int)? {
        let areas = displays.map { Area(x: $0.x, y: $0.y, width: $0.width, height: $0.height) } + others
        guard let first = areas.first, !displays.isEmpty else { return nil }
        var (left, top, right, bottom) = (first.x, first.y, first.right, first.bottom)
        for area in areas.dropFirst() {
            left = min(left, area.x)
            top = min(top, area.y)
            right = max(right, area.right)
            bottom = max(bottom, area.bottom)
        }
        return (left, top, right - left, bottom - top)
    }

    // The tablet's place, 0 to 32,767 each way, of a display's pixel, whose display is `pixels` in size; nil for a
    // display the layout lacks.
    public func tabletPoint(of point: DisplayPoint, pixels: (width: Int, height: Int)) -> (x: Int, y: Int)? {
        guard let display = display(point.display), let bounds, bounds.width > 0, bounds.height > 0,
            pixels.width > 0, pixels.height > 0
        else { return nil }
        let (u, v) = ((Double(point.x) + 0.5) / Double(pixels.width), (Double(point.y) + 0.5) / Double(pixels.height))
        let (a, b) = display.transform.output(ofBuffer: u, v)
        let x = Double(display.x) + a * Double(display.width)
        let y = Double(display.y) + b * Double(display.height)
        let range = Self.tabletRange
        func tablet(_ value: Double, _ start: Int, _ length: Int) -> Int {
            let scaled = ((value - Double(start)) / Double(length) * Double(range.upperBound)).rounded()
            return min(max(Int(scaled), range.lowerBound), range.upperBound)
        }
        return (tablet(x, bounds.x, bounds.width), tablet(y, bounds.y, bounds.height))
    }

    // The display and pixel at a point of the desktop, in the layout's units; nil off every output. `pixels` gives each
    // display's size.
    public func displayPoint(atDesktop x: Double, _ y: Double, pixels: (Int) -> (width: Int, height: Int)?)
        -> DisplayPoint?
    {
        for display in displays.sorted(by: { $0.display < $1.display }) {
            guard Double(display.x) <= x, x < Double(display.right), Double(display.y) <= y,
                y < Double(display.bottom), let size = pixels(display.display), size.width > 0, size.height > 0
            else { continue }
            let a = (x - Double(display.x)) / Double(display.width)
            let b = (y - Double(display.y)) / Double(display.height)
            let (u, v) = display.transform.buffer(ofOutput: a, b)
            return DisplayPoint(
                x: min(max(Int((u * Double(size.width)).rounded(.down)), 0), size.width - 1),
                y: min(max(Int((v * Double(size.height)).rounded(.down)), 0), size.height - 1),
                display: display.display)
        }
        return nil
    }

    // A report is used only when it names connected ports alone, each once and display 0 among them, with sizes and
    // places a desktop can have; a connected port the desktop doesn't show is left out. The guest is untrusted.
    public func checked(connected: Set<Int>) throws -> DesktopLayout {
        func refuse(_ reason: String) -> DesktopLayoutError { DesktopLayoutError.invalid(reason) }
        guard (1...Self.longestName).contains(desktop.unicodeScalars.count) else {
            throw refuse("its desktop has no fit name")
        }
        guard !displays.isEmpty, displays.count <= DisplaySpec.counts.upperBound else {
            throw refuse("it lists \(displays.count) displays")
        }
        var seen = Set<Int>()
        for display in displays {
            guard seen.insert(display.display).inserted else {
                throw refuse("it lists display \(display.display) twice")
            }
            guard connected.contains(display.display) else {
                throw refuse("it lists display \(display.display), which is not connected")
            }
            guard (1...Self.longestName).contains(display.connector.unicodeScalars.count),
                display.connector.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) })
            else { throw refuse("display \(display.display) has no fit connector name") }
            guard display.width > 0, display.height > 0 else {
                throw refuse("display \(display.display) is \(display.width) x \(display.height)")
            }
            let range = Self.coordinateRange
            guard range.contains(display.x), range.contains(display.y), range.contains(display.right),
                range.contains(display.bottom)
            else { throw refuse("display \(display.display) lies outside ±\(range.upperBound)") }
            guard display.scale.isFinite, display.scale > 0, display.scale <= Self.largestScale else {
                throw refuse("display \(display.display) has scale \(display.scale)")
            }
        }
        guard seen.contains(0) else { throw refuse("it lacks display 0") }
        guard others.count <= Self.mostOthers else { throw refuse("it lists \(others.count) other outputs") }
        for other in others {
            let range = Self.coordinateRange
            guard other.width > 0, other.height > 0, range.contains(other.x), range.contains(other.y),
                range.contains(other.right), range.contains(other.bottom)
            else { throw refuse("another output is \(other.width) x \(other.height) at \(other.x), \(other.y)") }
        }
        return self
    }

    // Two displays share a place, so that one hides the other, which a desktop does with a new output it mirrors.
    public var overlapping: [(Int, Int)] {
        var pairs: [(Int, Int)] = []
        for (index, display) in displays.enumerated() {
            for other in displays[(index + 1)...] where display.overlaps(other) {
                pairs.append((display.display, other.display))
            }
        }
        return pairs
    }

    // Each display at the same place, ignoring which report it came in.
    public func samePlaces(as other: DesktopLayout) -> Bool {
        units == other.units
            && displays.sorted { $0.display < $1.display } == other.displays.sorted { $0.display < $1.display }
            && Set(others) == Set(other.others)
    }
}

// Where the host asks the desktop to place a display, in the layout's units.
public struct DesktopPlace: Codable, Hashable, Sendable {
    public var display: Int
    public var x: Int
    public var y: Int

    public init(display: Int, x: Int, y: Int) {
        self.display = display
        self.x = x
        self.y = y
    }
}

public enum DesktopLayoutError: Error, Hashable, Sendable, CustomStringConvertible {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let reason): "The guest agent's display layout was not used: \(reason)."
        }
    }
}

extension DesktopLayout {
    // An X11 desktop's root pixels, which AT-SPI gives frames in, as a box on the display under its centre, cut to
    // that display; nil for a box over no display. `pixels` gives each display's size (ADR-0226).
    public func box(ofRoot box: ElementBox, pixels: (Int) -> (width: Int, height: Int)?) -> ElementBox? {
        let centre = (Double(box.x) + Double(box.width) / 2, Double(box.y) + Double(box.height) / 2)
        guard let at = displayPoint(atDesktop: centre.0, centre.1, pixels: pixels),
            let output = display(at.display), let size = pixels(at.display), output.width > 0, output.height > 0
        else { return nil }
        let (scaleX, scaleY) = (
            Double(size.width) / Double(output.width), Double(size.height) / Double(output.height)
        )
        let left = max(0, Int((Double(box.x - output.x) * scaleX).rounded(.down)))
        let top = max(0, Int((Double(box.y - output.y) * scaleY).rounded(.down)))
        let right = min(size.width, Int((Double(box.x + box.width - output.x) * scaleX).rounded(.up)))
        let bottom = min(size.height, Int((Double(box.y + box.height - output.y) * scaleY).rounded(.up)))
        guard right > left, bottom > top else { return nil }
        return ElementBox(x: left, y: top, width: right - left, height: bottom - top, display: at.display)
    }
}

// What the engine sees of a scanout the guest set up: the resource it shows and the rectangle of it.
public struct ScanoutPlacement: Hashable, Sendable {
    public var display: Int
    public var resource: UInt32
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(display: Int, resource: UInt32, x: Int, y: Int, width: Int, height: Int) {
        self.display = display
        self.resource = resource
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

extension DesktopLayout {
    // The engine's guess before the agent reports, in pixels: one resource that every set-up scanout shows is X.Org's
    // framebuffer, whose CRTCs scan out at their places on the root window; otherwise the scanouts side by side from
    // display 0, as GET_DISPLAY_INFO suggests and mutter and Hyprland place new outputs. Nil without display 0.
    public static func guessed(from scanouts: [ScanoutPlacement]) -> DesktopLayout? {
        let sorted = scanouts.sorted { $0.display < $1.display }
        guard sorted.first?.display == 0 else { return nil }
        let sharesOneResource = Set(sorted.map(\.resource)).count == 1
        var x = 0
        let displays = sorted.map { scanout in
            defer { x += scanout.width }
            return Display(
                display: scanout.display, connector: "Virtual-\(scanout.display + 1)",
                x: sharesOneResource ? scanout.x : x, y: sharesOneResource ? scanout.y : 0, width: scanout.width,
                height: scanout.height, primary: scanout.display == 0)
        }
        return DesktopLayout(desktop: deviceDesktop, units: .pixels, displays: displays)
    }
}

// Where the layout the host maps the pointer by comes from (ADR-0226).
public enum DesktopLayoutSource: Codable, Hashable, Sendable, CustomStringConvertible {
    // The guest agent's report: every display takes the pointer.
    case agent
    // The engine's guess: display 0 alone takes the pointer.
    case device
    // The agent can't read this desktop's layout, with its words; display 0 alone takes the pointer.
    case unreadable(String)

    public var description: String {
        switch self {
        case .agent: "the guest agent"
        case .device: "the display device, until the guest agent reports"
        case .unreadable(let reason): "the display device: \(reason)"
        }
    }

    public var takesEveryDisplay: Bool {
        self == .agent
    }
}

extension DesktopLayoutSource: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case agent, device, unreadable
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .agent: .agent
        case .device: .device
        case .unreadable: .unreadable
        }
    }
}

extension DesktopLayoutSource {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .agent: self = .agent
        case .device: self = .device
        case .unreadable: self = .unreadable(try coded.value("reason"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .agent, .device: try CaseEncoder.name(encodedCase, to: encoder)
        case .unreadable(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}
