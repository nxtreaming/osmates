import Foundation

// What an app window host and its machine's worker say to each other, and a launcher to osmatesd (ADR-0249). A
// launcher links only this module and OSMatesSeamlessHost, so nothing here imports another of OSMates' modules.

// Mac global points, y up from the main screen's bottom.
public struct WireRect: Codable, Hashable, Sendable {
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
}

// The display's pixels, y down from its top left.
public struct WirePixelRect: Codable, Hashable, Sendable {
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
}

public struct HostWindowState: Codable, Hashable, Sendable {
    public var id: UInt64
    public var windowNumber: Int
    public var isKey: Bool
    public var isMain: Bool
    public var isMiniaturized: Bool
    public var isVisible: Bool
    // Only when the Mac changed the frame itself, as window tiling does.
    public var frame: WireRect?

    public init(
        id: UInt64, windowNumber: Int, isKey: Bool, isMain: Bool, isMiniaturized: Bool, isVisible: Bool,
        frame: WireRect? = nil
    ) {
        self.id = id
        self.windowNumber = windowNumber
        self.isKey = isKey
        self.isMain = isMain
        self.isMiniaturized = isMiniaturized
        self.isVisible = isVisible
        self.frame = frame
    }
}

// A magnify carries its magnification in `deltaX`.
public struct WirePointer: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case move, down, up, drag, scroll, magnify
    }

    public var kind: Kind
    public var button: Int?
    public var x: Double
    public var y: Double
    public var deltaX: Double
    public var deltaY: Double
    public var precise: Bool
    public var phase: UInt
    public var window: UInt64
    public var clickCount: Int

    public init(
        kind: Kind, button: Int? = nil, x: Double, y: Double, deltaX: Double = 0, deltaY: Double = 0,
        precise: Bool = false, phase: UInt = 0, window: UInt64, clickCount: Int = 0
    ) {
        self.kind = kind
        self.button = button
        self.x = x
        self.y = y
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.precise = precise
        self.phase = phase
        self.window = window
        self.clickCount = clickCount
    }
}

public struct WireKey: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case down, up, flags
    }

    public var serial: UInt64
    public var kind: Kind
    public var keyCode: UInt16
    public var modifiers: UInt
    // What the Mac's layout types for the key with Command alone.
    public var characters: String?
    public var isRepeat: Bool
    public var window: UInt64
    // The event's keyboard type, which tells ANSI, ISO and JIS keyboards apart.
    public var keyboardType: Int
    // The host's own menus took the key, as they do ⌘Q and ⌘V: it comes for the worker to know that Command went with
    // a key, and no keySteps answers it.
    public var menusTook: Bool

    public init(
        serial: UInt64, kind: Kind, keyCode: UInt16, modifiers: UInt, characters: String?, isRepeat: Bool,
        window: UInt64, keyboardType: Int = 0, menusTook: Bool = false
    ) {
        self.serial = serial
        self.kind = kind
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.characters = characters
        self.isRepeat = isRepeat
        self.window = window
        self.keyboardType = keyboardType
        self.menusTook = menusTook
    }
}

public struct WirePaste: Codable, Hashable, Sendable {
    public var text: String?
    // A PNG or a TIFF.
    public var image: Data?
    public var files: [String]
    // Marked as a password manager marks what it copies, which the guest's clipboard keeps out of its history.
    public var concealed: Bool

    public init(text: String? = nil, image: Data? = nil, files: [String] = [], concealed: Bool = false) {
        self.text = text
        self.image = image
        self.files = files
        self.concealed = concealed
    }
}

public enum WireWindowAction: String, Codable, Sendable {
    case minimize, restore, close, focus
}

public enum HostMessage: Codable, Hashable, Sendable {
    // `app` is nil for the worker's own host.
    case hello(build: String, app: String?, opened: Bool)
    case windows([HostWindowState])
    case active(Bool)
    case pointer(WirePointer)
    case key(WireKey)
    case paste(WirePaste)
    case act(window: UInt64, action: WireWindowAction)
    case quitApp
    case released(slot: Int, number: UInt64)
    case leave
}

public struct HostWindowSpec: Codable, Hashable, Sendable {
    public var id: UInt64
    public var title: String
    // The guest window's outer rectangle.
    public var frame: WireRect
    // What shows of the guest's pixels, in the window's points from its bottom left.
    public var content: WireRect
    public var crop: WirePixelRect
    public var cornerRadius: Double
    public var canBecomeKey: Bool
    public var ignoresInput: Bool
    public var minimized: Bool
    public var ownedBy: UInt64
    // 0 in front, among this host's windows.
    public var order: Int
    // Bring it to the front of this app's windows now.
    public var front: Bool
    // In the Window and Dock menus.
    public var listed: Bool

    public init(
        id: UInt64, title: String, frame: WireRect, content: WireRect, crop: WirePixelRect, cornerRadius: Double,
        canBecomeKey: Bool, ignoresInput: Bool, minimized: Bool, ownedBy: UInt64, order: Int, front: Bool,
        listed: Bool
    ) {
        self.id = id
        self.title = title
        self.frame = frame
        self.content = content
        self.crop = crop
        self.cornerRadius = cornerRadius
        self.canBecomeKey = canBecomeKey
        self.ignoresInput = ignoresInput
        self.minimized = minimized
        self.ownedBy = ownedBy
        self.order = order
        self.front = front
        self.listed = listed
    }
}

public struct WireCursor: Codable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var hotX: Int
    public var hotY: Int
    public var pointsWide: Double
    // BGRA, premultiplied, top row first.
    public var pixels: Data

    public init(width: Int, height: Int, hotX: Int, hotY: Int, pointsWide: Double, pixels: Data) {
        self.width = width
        self.height = height
        self.hotX = hotX
        self.hotY = hotY
        self.pointsWide = pointsWide
        self.pixels = pixels
    }
}

public enum WorkerMessage: Codable, Hashable, Sendable {
    case welcome(machineName: String, appName: String?)
    // The surface itself rides beside the message.
    case surface(slot: Int, width: Int, height: Int)
    case frame(slot: Int, number: UInt64)
    case windows([HostWindowSpec])
    case activate
    // The host, the active app, activates the app of this process itself.
    case yield(to: Int32)
    case cursor(WireCursor?)
    case keySteps(serial: UInt64, menus: Bool)
    case beep
    // Bounce the Dock tile once: the guest brought a window of this app forward while another Mac app is active.
    case attention
    case end(reason: String?)
}

// A launcher's one request to osmatesd, on its launcher service.
public enum LauncherRequest: Codable, Hashable, Sendable {
    case connect(machine: String, app: String, build: String, opened: Bool)
}

public enum LauncherAnswer: Codable, Hashable, Sendable {
    // The worker's endpoint rides beside the answer.
    case endpoint
    // Every launcher was written again for osmatesd's build: open this one anew.
    case rewritten
    case refused(reason: String)
}

public enum WireKeys {
    public static let message = "m"
    public static let surface = "s"
    public static let endpoint = "e"
    public static let launcherService = "com.osmates.OSMates.Daemon.launcher"
    public static let machineInfoKey = "OSMatesMachine"
    public static let appInfoKey = "OSMatesApp"
    // osmatesd's build that wrote the launcher, which it sends back in `connect`; empty in the template.
    public static let buildInfoKey = "OSMatesBuild"
    // The team osmatesd and the worker are signed by, which the template takes from its build; empty when unsigned.
    public static let teamInfoKey = "OSMatesTeam"
    public static let daemonIdentifier = "com.osmates.OSMates.Daemon"
    public static let workerIdentifier = "com.osmates.OSMates.Worker"
    // What osmatesd passes a launcher it opens for windows the guest showed, so that it does not open the app again.
    public static let shownArgument = "--shown-by-osmates"
}
