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

// An app of the guest's Start menu (ADR-0249 point 5).
public struct GuestApp: Codable, Hashable, Sendable {
    // Its parsing name in the apps folder, which `apps/open` and `apps/icon` take.
    public var id: String
    public var name: String
    // The SHA-256 of its icon's pixels, in hexadecimal.
    public var icon: String

    public init(id: String, name: String, icon: String) {
        self.id = id
        self.name = name
        self.icon = icon
    }
}

public struct GuestAppList: Codable, Hashable, Sendable {
    public var digest: String
    public var apps: [GuestApp]

    public init(digest: String, apps: [GuestApp]) {
        self.digest = digest
        self.apps = apps
    }
}

// An app's icon: premultiplied BGRA, top row first.
public struct GuestAppIcon: Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var hash: String
    public var pixels: Data

    public init(width: Int, height: Int, hash: String, pixels: Data) {
        self.width = width
        self.height = height
        self.hash = hash
        self.pixels = pixels
    }
}

// Where a machine's seamless mode stands, as the CLI, MCP and the library show it (ADR-0249 point 2).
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

// A launcher osmatesd wrote for one app of a machine (ADR-0249 point 12).
public struct LauncherRecord: Codable, Hashable, Sendable {
    public var app: String
    public var name: String
    // The bundle's file name in the machine's folder.
    public var file: String
    public var identifier: String
    public var codeDirectoryHash: String
    public var build: String
    public var icon: String

    public init(
        app: String, name: String, file: String, identifier: String, codeDirectoryHash: String, build: String,
        icon: String
    ) {
        self.app = app
        self.name = name
        self.file = file
        self.identifier = identifier
        self.codeDirectoryHash = codeDirectoryHash
        self.build = build
        self.icon = icon
    }
}
