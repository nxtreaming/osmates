import Foundation

// What a seamless window host and its machine's worker say to each other, and a launcher to osmatesd (ADR-0249). A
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

    public init(
        serial: UInt64, kind: Kind, keyCode: UInt16, modifiers: UInt, characters: String?, isRepeat: Bool,
        window: UInt64
    ) {
        self.serial = serial
        self.kind = kind
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.characters = characters
        self.isRepeat = isRepeat
        self.window = window
    }
}

public struct WirePaste: Codable, Hashable, Sendable {
    public var text: String?
    // A PNG or a TIFF.
    public var image: Data?
    public var files: [String]

    public init(text: String? = nil, image: Data? = nil, files: [String] = []) {
        self.text = text
        self.image = image
        self.files = files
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
    case yield(to: Int32)
    case cursor(WireCursor?)
    case keySteps(serial: UInt64, menus: Bool)
    case beep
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
}
