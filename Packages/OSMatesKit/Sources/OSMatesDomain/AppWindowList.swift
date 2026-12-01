#if DEBUG
    import Foundation

    // Which app a watch of windows follows: by its image name, compared without case, or by its process.
    public enum AppWindowApp: Hashable, Sendable {
        case image(String)
        case process(UInt32)

        // An image name without a folder, as Windows names a process.
        public var isValid: Bool {
            switch self {
            case .image(let name): (1...260).contains(name.utf16.count) && !name.contains(where: { "\\/".contains($0) })
            case .process: true
            }
        }
    }

    // DWM frames in the guest's physical pixels; `placement(of:displayWidth:displayHeight:)` cuts one to the display.
    public struct AppWindowList: Decodable, Hashable, Sendable {
        public enum Woke: String, Decodable, Sendable {
            // At once, as the host's generation was not the agent's.
            case now
            case hook
            case poll
            case time
        }

        public enum Monitor: String, Decodable, Sendable {
            case gpu, firmware, other
        }

        public enum State: String, Decodable, Sendable {
            case normal, minimized, maximized
        }

        public enum Kind: String, Decodable, Sendable {
            case main, owned, popup, tool
        }

        public struct Frame: Decodable, Hashable, Sendable {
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
        }

        // The GPU's source in the virtual screen, and its DPI.
        public struct Display: Decodable, Hashable, Sendable {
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

        public struct Window: Decodable, Hashable, Sendable {
            public var handle: UInt64
            public var process: UInt32
            public var app: String
            public var title: String
            public var titleCut: Bool
            public var frame: Frame
            // The index in the whole chain of visible windows, 0 on top.
            public var z: Int
            public var dpi: Int
            public var monitor: Monitor
            public var state: State
            public var cloaked: Bool
            public var owner: UInt64
            public var kind: Kind
            public var topmost: Bool

            public init(
                handle: UInt64, process: UInt32, app: String, title: String, titleCut: Bool, frame: Frame, z: Int,
                dpi: Int, monitor: Monitor, state: State, cloaked: Bool, owner: UInt64, kind: Kind, topmost: Bool
            ) {
                self.handle = handle
                self.process = process
                self.app = app
                self.title = title
                self.titleCut = titleCut
                self.frame = frame
                self.z = z
                self.dpi = dpi
                self.monitor = monitor
                self.state = state
                self.cloaked = cloaked
                self.owner = owner
                self.kind = kind
                self.topmost = topmost
            }
        }

        // Another program's window above one of the app's that crosses its frame.
        public struct Cover: Decodable, Hashable, Sendable {
            public var handle: UInt64
            public var process: UInt32
            public var app: String
            public var frame: Frame
            public var z: Int

            public init(handle: UInt64, process: UInt32, app: String, frame: Frame, z: Int) {
                self.handle = handle
                self.process = process
                self.app = app
                self.frame = frame
                self.z = z
            }
        }

        public var generation: UInt64
        public var woke: Woke
        // Nil while only the firmware's framebuffer shows.
        public var display: Display?
        public var foreground: UInt64
        public var windows: [Window]
        public var above: [Cover]

        public init(
            generation: UInt64, woke: Woke, display: Display?, foreground: UInt64, windows: [Window], above: [Cover]
        ) {
            self.generation = generation
            self.woke = woke
            self.display = display
            self.foreground = foreground
            self.windows = windows
            self.above = above
        }

        public static let maximumWindows = 64
        public static let coordinates = -32767...32767
        public static let dpis = 96...480
        public static let maximumTitleUnits = 256
        public static let maximumAppUnits = 260

        // A window partly or wholly off the display is a PC's normal answer, so only what no Windows gives is refused.
        public func validate() throws(AppWindowListError) {
            guard windows.count <= Self.maximumWindows, above.count <= Self.maximumWindows else {
                throw .invalid("\(windows.count) windows and \(above.count) covers, more than \(Self.maximumWindows)")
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
            for window in windows {
                try Self.check(window.frame)
                try Self.check(window.app, at: Self.maximumAppUnits)
                try Self.check(window.title, at: Self.maximumTitleUnits)
                guard window.z >= 0 else { throw .invalid("a window at z \(window.z)") }
                guard Self.dpis.contains(window.dpi) else { throw .invalid("a window at \(window.dpi) DPI") }
            }
            for cover in above {
                try Self.check(cover.frame)
                try Self.check(cover.app, at: Self.maximumAppUnits)
                guard cover.z >= 0 else { throw .invalid("a cover at z \(cover.z)") }
            }
        }

        private static func check(_ frame: Frame) throws(AppWindowListError) {
            guard [frame.left, frame.top, frame.right, frame.bottom].allSatisfy(coordinates.contains),
                frame.right > frame.left, frame.bottom > frame.top
            else {
                throw .invalid("a frame from (\(frame.left), \(frame.top)) to (\(frame.right), \(frame.bottom))")
            }
        }

        private static func check(_ text: String, at limit: Int) throws(AppWindowListError) {
            guard text.utf16.count <= limit else { throw .invalid("a text of \(text.utf16.count) units") }
        }

        // The app's main window an app window follows: the topmost unowned one that is not cloaked.
        public var main: Window? {
            windows.first { $0.kind == .main && !$0.cloaked }
        }

        // A frame relative to the GPU's source, cut to the size the host's display has: never the size the guest names.
        public func placement(of frame: Frame, displayWidth: Int, displayHeight: Int) -> AppWindowPlacement {
            let originX = display?.x ?? 0
            let originY = display?.y ?? 0
            let left = frame.left - originX
            let top = frame.top - originY
            let right = frame.right - originX
            let bottom = frame.bottom - originY
            let visibleLeft = max(left, 0)
            let visibleTop = max(top, 0)
            let visibleRight = min(right, displayWidth)
            let visibleBottom = min(bottom, displayHeight)
            guard visibleRight > visibleLeft, visibleBottom > visibleTop else { return .offDisplay }
            let visible = DisplayRect(
                x: visibleLeft, y: visibleTop, width: visibleRight - visibleLeft, height: visibleBottom - visibleTop)
            let isWhole = visible == DisplayRect(x: left, y: top, width: right - left, height: bottom - top)
            return isWhole ? .onDisplay(visible) : .partlyOff(visible)
        }
    }

    public enum AppWindowPlacement: Hashable, Sendable {
        case onDisplay(DisplayRect)
        // The part on the display, which shows.
        case partlyOff(DisplayRect)
        // Its last crop stays.
        case offDisplay

        public var visible: DisplayRect? {
            switch self {
            case .onDisplay(let rect), .partlyOff(let rect): rect
            case .offDisplay: nil
            }
        }
    }

    public enum AppWindowListError: Error, CustomStringConvertible {
        case invalid(String)

        public var description: String {
            switch self {
            case .invalid(let what): "The agent listed \(what)."
            }
        }
    }
#endif
