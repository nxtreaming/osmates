import Foundation

// The windows of the person's desktop in a Windows guest, as the agent's `windows/watch` lists them (ADR-0249 point 5).
// Frames are physical pixels in the guest's virtual screen.
public struct GuestWindowList: Codable, Hashable, Sendable {
    public enum Woke: String, Codable, Sendable {
        // At once, as the host's generation was not the agent's.
        case now
        case hook
        case poll
        case time
    }

    public enum State: String, Codable, Sendable {
        case normal, minimized, maximized
    }

    public enum Kind: String, Codable, Sendable {
        case main, owned, popup, tool, menu, tip
    }

    public enum Corners: String, Codable, Sendable {
        case round, small, square
    }

    public struct Frame: Codable, Hashable, Sendable {
        public var left: Int
        public var top: Int
        public var right: Int
        public var bottom: Int

        public init(left: Int, top: Int, right: Int, bottom: Int) {
            self.left = left
            self.top = top
            self.right = right
            self.bottom = bottom
        }

        public var width: Int { right - left }
        public var height: Int { bottom - top }
    }

    // The GPU's source in the virtual screen, and its DPI.
    public struct Display: Codable, Hashable, Sendable {
        public var x: Int
        public var y: Int
        public var width: Int
        public var height: Int
        public var dpi: Int

        public init(x: Int, y: Int, width: Int, height: Int, dpi: Int) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.dpi = dpi
        }
    }

    public struct Window: Codable, Hashable, Sendable {
        public var handle: UInt64
        public var process: UInt32
        // The program's file name.
        public var image: String
        // The window's AppUserModelID, in the form the Start menu's apps folder names its apps.
        public var app: String
        public var title: String
        public var titleCut: Bool
        // DWM's extended frame bounds: what the person sees.
        public var frame: Frame
        // The window's rectangle with its invisible resize borders.
        public var outer: Frame
        // The index in the whole chain of visible windows, 0 on top.
        public var z: Int
        public var dpi: Int
        public var state: State
        // The window it is owned by, 0 for none.
        public var ownedBy: UInt64
        public var kind: Kind
        public var topmost: Bool
        public var activates: Bool
        public var enabled: Bool
        public var corners: Corners
        // Above the agent's integrity, which Windows keeps it from moving, ordering or focusing.
        public var elevated: Bool

        public init(
            handle: UInt64, process: UInt32, image: String, app: String, title: String, titleCut: Bool, frame: Frame,
            outer: Frame, z: Int, dpi: Int, state: State, ownedBy: UInt64, kind: Kind, topmost: Bool, activates: Bool,
            enabled: Bool, corners: Corners, elevated: Bool
        ) {
            self.handle = handle
            self.process = process
            self.image = image
            self.app = app
            self.title = title
            self.titleCut = titleCut
            self.frame = frame
            self.outer = outer
            self.z = z
            self.dpi = dpi
            self.state = state
            self.ownedBy = ownedBy
            self.kind = kind
            self.topmost = topmost
            self.activates = activates
            self.enabled = enabled
            self.corners = corners
            self.elevated = elevated
        }
    }

    public var generation: UInt64
    public var woke: Woke
    // Nil while only the firmware's framebuffer shows.
    public var display: Display?
    public var workArea: Frame?
    public var foreground: UInt64
    public var windows: [Window]

    public init(
        generation: UInt64, woke: Woke, display: Display?, workArea: Frame?, foreground: UInt64, windows: [Window]
    ) {
        self.generation = generation
        self.woke = woke
        self.display = display
        self.workArea = workArea
        self.foreground = foreground
        self.windows = windows
    }

    public static let maximumWindows = 128
    public static let coordinates = -32767...32767
    public static let dpis = 96...480
    public static let maximumBorder = 64
    public static let maximumTitleUnits = 256
    public static let maximumImageUnits = 260
    public static let maximumAppUnits = 512

    // Only what no Windows gives is refused: a window partly or wholly off the display is a PC's normal answer
    // (ADR-0249 point 6).
    public func validate() throws(GuestWindowListError) {
        guard windows.count <= Self.maximumWindows else {
            throw .invalid("\(windows.count) windows, more than \(Self.maximumWindows)")
        }
        if let display {
            let sides = 1...Self.coordinates.upperBound
            guard sides.contains(display.width), sides.contains(display.height),
                Self.coordinates.contains(display.x), Self.coordinates.contains(display.y),
                Self.coordinates.contains(display.x + display.width),
                Self.coordinates.contains(display.y + display.height)
            else {
                throw .invalid("a display of \(display.width) x \(display.height) at (\(display.x), \(display.y))")
            }
            guard Self.dpis.contains(display.dpi) else { throw .invalid("a display at \(display.dpi) DPI") }
        }
        if let workArea {
            guard display != nil else { throw .invalid("a work area without a display") }
            try Self.check(workArea)
        }
        var handles: Set<UInt64> = []
        var places: Set<Int> = []
        for window in windows {
            guard window.handle != 0, handles.insert(window.handle).inserted else {
                throw .invalid("window \(window.handle) twice or as 0")
            }
            guard window.z >= 0, places.insert(window.z).inserted else {
                throw .invalid("two windows at z \(window.z), or one below 0")
            }
            guard window.ownedBy != window.handle else { throw .invalid("window \(window.handle) owned by itself") }
            try Self.check(window.frame)
            try Self.check(window.outer)
            let borders = [
                window.frame.left - window.outer.left, window.frame.top - window.outer.top,
                window.outer.right - window.frame.right, window.outer.bottom - window.frame.bottom,
            ]
            guard borders.allSatisfy((0...Self.maximumBorder).contains) else {
                throw .invalid("window \(window.handle) with borders of \(borders) pixels around its frame")
            }
            guard Self.dpis.contains(window.dpi) else { throw .invalid("a window at \(window.dpi) DPI") }
            try Self.check(window.title, at: Self.maximumTitleUnits)
            try Self.check(window.image, at: Self.maximumImageUnits)
            try Self.check(window.app, at: Self.maximumAppUnits)
        }
        let ownedBy = Dictionary(windows.map { ($0.handle, $0.ownedBy) }) { first, _ in first }
        for window in windows {
            var above = window.ownedBy
            for _ in 0..<windows.count where above != 0 {
                guard above != window.handle else {
                    throw .invalid("window \(window.handle) owned by itself through others")
                }
                above = ownedBy[above] ?? 0
            }
        }
    }

    private static func check(_ frame: Frame) throws(GuestWindowListError) {
        guard [frame.left, frame.top, frame.right, frame.bottom].allSatisfy(coordinates.contains),
            frame.right > frame.left, frame.bottom > frame.top
        else {
            throw .invalid("a frame from (\(frame.left), \(frame.top)) to (\(frame.right), \(frame.bottom))")
        }
    }

    private static func check(_ text: String, at limit: Int) throws(GuestWindowListError) {
        guard text.utf16.count <= limit else { throw .invalid("a text of \(text.utf16.count) units, past \(limit)") }
    }

    // A frame of the virtual screen as pixels of the display, whose top left is (0, 0).
    public func onDisplay(_ frame: Frame) -> Frame {
        let (x, y) = (display?.x ?? 0, display?.y ?? 0)
        return Frame(left: frame.left - x, top: frame.top - y, right: frame.right - x, bottom: frame.bottom - y)
    }

    public func window(_ handle: UInt64) -> Window? {
        windows.first { $0.handle == handle }
    }
}

// What the worker asks of one guest window (ADR-0249 point 5).
public enum GuestWindowAction: Hashable, Sendable {
    case focus
    case place(GuestWindowList.Frame)
    case minimize
    case restore
    case maximize
    case close
}

public struct GuestWindowActResult: Codable, Hashable, Sendable {
    // False when Windows refused, or the window is not one the agent lists.
    public var done: Bool
    public var foreground: UInt64

    public init(done: Bool, foreground: UInt64) {
        self.done = done
        self.foreground = foreground
    }
}

// Where a machine's apps-only view stands, as the CLI, MCP and the library show it (ADR-0249 point 2).
public struct SeamlessState: Codable, Hashable, Sendable {
    public var machine: String
    public var on: Bool
    public var windows: Int
    public var apps: Int
    // Why it is off when it was asked on.
    public var reason: String?

    public init(machine: String, on: Bool, windows: Int, apps: Int, reason: String? = nil) {
        self.machine = machine
        self.on = on
        self.windows = windows
        self.apps = apps
        self.reason = reason
    }
}

public enum GuestWindowListError: Error, CustomStringConvertible {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let what): "The agent listed \(what)."
        }
    }
}
