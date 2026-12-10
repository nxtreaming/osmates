import Foundation
import IOSurface
import XPC

public enum WireError: Error, Hashable, Sendable {
    case tooLarge(bytes: Int, limit: Int)
    case malformed(String)
}

// What either end refuses past, so that neither decodes more than a message of its kind can hold.
public enum WireLimits {
    // A paste's image (16 MiB, a third more in base64) and its text (4 MiB) fit with room for escaping and paths.
    public static let pasteMessage = 32 << 20
    // Every other message: 64 windows with their titles, or a 256 by 256 cursor in base64, take a fraction of it.
    public static let message = 1 << 20
    // A launcher's names and ids.
    public static let launcherMessage = 64 << 10
    public static let pasteImage = 16 << 20
    public static let pasteText = 4 << 20
    public static let pasteFiles = 1024
    public static let path = 1024
    public static let cursorSide = 256
    public static let windows = 64
    public static let slots = 8
    public static let surfaceSide = 16384
    // Points either way from the main screen's origin, and a window's size, past any arrangement of screens.
    public static let coordinate = 1_000_000.0
    public static let cornerRadius = 64.0
    // UTF-8 bytes: titles and names, which the worker cuts far shorter; a guest app's id, 512 UTF-16 units.
    public static let text = 1024
    public static let appID = 2048
    public static let build = 256
    public static let reason = 4096
    public static let characters = 64
}

// A host's and a worker's messages as `XPCDictionary`s: the JSON of the message under "m", and an IOSurface under "s"
// beside the one that carries it.
extension HostMessage {
    public func encoded() throws(WireError) -> XPCDictionary {
        try validate()
        var dictionary = XPCDictionary()
        try WireCoding.put(self, into: &dictionary, limit: limit)
        return dictionary
    }

    public init(_ dictionary: XPCDictionary) throws(WireError) {
        let (message, size) = try WireCoding.take(HostMessage.self, from: dictionary, limit: WireLimits.pasteMessage)
        guard size <= message.limit else { throw .tooLarge(bytes: size, limit: message.limit) }
        try WireCoding.refuse(dictionary, keys: [WireKeys.surface, WireKeys.endpoint])
        try message.validate()
        self = message
    }

    var limit: Int {
        if case .paste = self { return WireLimits.pasteMessage }
        return WireLimits.message
    }

    public func validate() throws(WireError) {
        switch self {
        case .hello(let build, let app, _):
            try WireCoding.check(build, WireLimits.build, "build")
            try WireCoding.check(app, WireLimits.appID, "app")
        case .windows(let states):
            guard states.count <= WireLimits.windows else { throw .malformed("more than 64 windows") }
            for frame in states.compactMap(\.frame) {
                try WireCoding.check(frame)
            }
        case .pointer(let pointer):
            try WireCoding.check([pointer.x, pointer.y, pointer.deltaX, pointer.deltaY], "pointer")
            guard (0...31).contains(pointer.button ?? 0), (0...1000).contains(pointer.clickCount) else {
                throw .malformed("a pointer's button or click count")
            }
        case .key(let key):
            try WireCoding.check(key.characters, WireLimits.characters, "characters")
            guard key.keyCode <= 0xFF else { throw .malformed("a key code") }
        case .paste(let paste):
            try paste.validate()
        case .released(let slot, _):
            try WireCoding.check(slot: slot)
        case .active, .act, .quitApp, .leave:
            break
        }
    }
}

extension WirePaste {
    public func validate() throws(WireError) {
        try WireCoding.check(text, WireLimits.pasteText, "text")
        if let image {
            guard image.count <= WireLimits.pasteImage else { throw .malformed("an image over 16 MiB") }
            guard Self.isImage(image) else { throw .malformed("an image that is not a PNG or a TIFF") }
        }
        guard files.count <= WireLimits.pasteFiles else { throw .malformed("more than 1,024 files") }
        for file in files {
            guard file.hasPrefix("/"), !file.contains("\0") else { throw .malformed("a file that is not a path") }
            try WireCoding.check(file, WireLimits.path, "path")
        }
    }

    // A PNG or a TIFF, by its first bytes.
    public static func isImage(_ data: Data) -> Bool {
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let tiffs: [[UInt8]] = [[0x49, 0x49, 0x2A, 0x00], [0x4D, 0x4D, 0x00, 0x2A]]
        return data.starts(with: png) || tiffs.contains { data.starts(with: $0) }
    }
}

extension WorkerMessage {
    // `surface` rides with `surface(slot:width:height:)` alone, and must be its size.
    public func encoded(surface: IOSurface? = nil) throws(WireError) -> XPCDictionary {
        try validate(surface: surface)
        var dictionary = XPCDictionary()
        try WireCoding.put(self, into: &dictionary, limit: WireLimits.message)
        if let surface {
            dictionary[WireKeys.surface] = IOSurfaceCreateXPCObject(surface)
        }
        return dictionary
    }

    public static func decoded(from dictionary: XPCDictionary) throws(WireError) -> (
        message: WorkerMessage, surface: IOSurface?
    ) {
        let message = try WireCoding.take(WorkerMessage.self, from: dictionary, limit: WireLimits.message).message
        try WireCoding.refuse(dictionary, keys: [WireKeys.endpoint])
        var surface: IOSurface?
        if let object: xpc_object_t = dictionary[WireKeys.surface] {
            guard let found = IOSurfaceLookupFromXPCObject(object) else {
                throw .malformed("the surface is not an IOSurface")
            }
            surface = found
        }
        try message.validate(surface: surface)
        return (message, surface)
    }

    public func validate(surface: IOSurface?) throws(WireError) {
        if case .surface(let slot, let width, let height) = self {
            try WireCoding.check(slot: slot)
            guard (1...WireLimits.surfaceSide).contains(width), (1...WireLimits.surfaceSide).contains(height) else {
                throw .malformed("a surface's size")
            }
            guard let surface else { throw .malformed("a surface message without its surface") }
            guard surface.width == width, surface.height == height, surface.bytesPerElement == 4,
                surface.pixelFormat == WireCoding.bgra
            else { throw .malformed("a surface that is not \(width) by \(height) BGRA") }
            return
        }
        guard surface == nil else { throw .malformed("a surface beside a message of no surface") }
        switch self {
        case .welcome(let machineName, let appName):
            try WireCoding.check(machineName, WireLimits.text, "machine name")
            try WireCoding.check(appName, WireLimits.text, "app name")
        case .frame(let slot, _):
            try WireCoding.check(slot: slot)
        case .windows(let specs):
            guard specs.count <= WireLimits.windows else { throw .malformed("more than 64 windows") }
            guard Set(specs.map(\.id)).count == specs.count else { throw .malformed("a window listed twice") }
            for spec in specs {
                try spec.validate()
            }
        case .yield(let process):
            guard process > 0 else { throw .malformed("a process") }
        case .cursor(let cursor):
            try cursor?.validate()
        case .end(let reason):
            try WireCoding.check(reason, WireLimits.reason, "reason")
        case .surface, .activate, .keySteps, .beep, .attention:
            break
        }
    }
}

extension HostWindowSpec {
    public func validate() throws(WireError) {
        try WireCoding.check(title, WireLimits.text, "title")
        try WireCoding.check(frame)
        try WireCoding.check(content)
        let side = 0...WireLimits.surfaceSide
        guard side.contains(crop.x), side.contains(crop.y), side.contains(crop.width), side.contains(crop.height) else {
            throw .malformed("a window's crop")
        }
        guard cornerRadius.isFinite, (0...WireLimits.cornerRadius).contains(cornerRadius) else {
            throw .malformed("a window's corner radius")
        }
        guard order >= 0 else { throw .malformed("a window's order") }
    }
}

extension WireCursor {
    public func validate() throws(WireError) {
        let side = 1...WireLimits.cursorSide
        guard side.contains(width), side.contains(height) else { throw .malformed("a cursor over 256 pixels") }
        guard (0..<width).contains(hotX), (0..<height).contains(hotY) else { throw .malformed("a cursor's hot spot") }
        guard pixels.count == width * height * 4 else { throw .malformed("a cursor's pixels are not its size") }
        guard pointsWide.isFinite, pointsWide > 0, pointsWide <= Double(WireLimits.cursorSide) else {
            throw .malformed("a cursor's width in points")
        }
    }
}

// What a launcher sends osmatesd, the request's JSON under "m", through XPC's coder rather than as a dictionary:
// osmatesd holds each message to its sender's code with `senderSatisfies`, which only a message the coder made allows.
public struct LauncherMessage: Codable, Sendable {
    public var m: String

    public init(_ request: LauncherRequest) throws(WireError) {
        try request.validate()
        m = try WireCoding.json(request, limit: WireLimits.launcherMessage)
    }

    public func request() throws(WireError) -> LauncherRequest {
        let request = try WireCoding.decode(LauncherRequest.self, from: m, limit: WireLimits.launcherMessage)
        try request.validate()
        return request
    }
}

// osmatesd's answer, its JSON under "m" and the worker's endpoint under "e" when it is `.endpoint`.
public struct LauncherReply: Codable, Sendable {
    public var m: String
    public var e: XPCEndpoint?

    public init(_ answer: LauncherAnswer, endpoint: XPCEndpoint? = nil) throws(WireError) {
        try answer.validate(endpoint: endpoint)
        m = try WireCoding.json(answer, limit: WireLimits.launcherMessage)
        e = endpoint
    }

    public func answer() throws(WireError) -> (answer: LauncherAnswer, endpoint: XPCEndpoint?) {
        let answer = try WireCoding.decode(LauncherAnswer.self, from: m, limit: WireLimits.launcherMessage)
        try answer.validate(endpoint: e)
        return (answer, e)
    }
}

extension LauncherRequest {
    public func validate() throws(WireError) {
        switch self {
        case .connect(let machine, let app, let build, _):
            try WireCoding.check(machine, WireLimits.build, "machine")
            try WireCoding.check(app, WireLimits.appID, "app")
            try WireCoding.check(build, WireLimits.build, "build")
        }
    }
}

extension LauncherAnswer {
    // `endpoint` rides with `.endpoint` alone, which needs it.
    public func validate(endpoint: XPCEndpoint?) throws(WireError) {
        switch self {
        case .endpoint:
            guard endpoint != nil else { throw .malformed("an endpoint answer without its endpoint") }
        case .refused(let reason):
            try WireCoding.check(reason, WireLimits.reason, "reason")
            fallthrough
        case .rewritten:
            guard endpoint == nil else { throw .malformed("an endpoint beside an answer of none") }
        }
    }
}

enum WireCoding {
    // kCVPixelFormatType_32BGRA, without CoreVideo.
    static let bgra: OSType = 0x4247_5241

    static func put(_ message: some Encodable, into dictionary: inout XPCDictionary, limit: Int) throws(WireError) {
        let data = try encode(message, limit: limit)
        dictionary[WireKeys.message] = data.withUnsafeBytes { xpc_data_create($0.baseAddress, $0.count) }
    }

    static func encode(_ message: some Encodable, limit: Int) throws(WireError) -> Data {
        let data: Data
        do {
            data = try JSONEncoder().encode(message)
        } catch {
            throw .malformed("cannot encode: \(error)")
        }
        guard data.count <= limit else { throw .tooLarge(bytes: data.count, limit: limit) }
        return data
    }

    static func json(_ message: some Encodable, limit: Int) throws(WireError) -> String {
        String(decoding: try encode(message, limit: limit), as: UTF8.self)
    }

    static func decode<Message: Decodable>(_ type: Message.Type, from json: String, limit: Int) throws(WireError)
        -> Message
    {
        let size = json.utf8.count
        guard size <= limit else { throw .tooLarge(bytes: size, limit: limit) }
        do {
            return try JSONDecoder().decode(Message.self, from: Data(json.utf8))
        } catch {
            throw .malformed("cannot decode \(Message.self): \(error)")
        }
    }

    // The size is checked before a byte is copied.
    static func take<Message: Decodable>(_ type: Message.Type, from dictionary: XPCDictionary, limit: Int)
        throws(WireError) -> (message: Message, size: Int)
    {
        guard let object: xpc_object_t = dictionary[WireKeys.message], xpc_get_type(object) == XPC_TYPE_DATA else {
            throw .malformed("no message")
        }
        let size = xpc_data_get_length(object)
        guard size <= limit else { throw .tooLarge(bytes: size, limit: limit) }
        let data = xpc_data_get_bytes_ptr(object).map { Data(bytes: $0, count: size) } ?? Data()
        do {
            return (try JSONDecoder().decode(Message.self, from: data), size)
        } catch {
            throw .malformed("cannot decode \(Message.self): \(error)")
        }
    }

    static func refuse(_ dictionary: XPCDictionary, keys: [String]) throws(WireError) {
        for key in keys {
            let object: xpc_object_t? = dictionary[key]
            guard object == nil else { throw .malformed("a message of its kind carries no \"\(key)\"") }
        }
    }

    static func check(_ text: String?, _ limit: Int, _ name: String) throws(WireError) {
        guard let text else { return }
        guard text.utf8.count <= limit else { throw .malformed("a \(name) over \(limit) bytes") }
    }

    static func check(_ values: [Double], _ name: String) throws(WireError) {
        guard values.allSatisfy({ $0.isFinite && abs($0) <= WireLimits.coordinate }) else {
            throw .malformed("a \(name) out of bounds")
        }
    }

    static func check(_ rect: WireRect) throws(WireError) {
        try check([rect.x, rect.y, rect.width, rect.height], "rectangle")
        guard rect.width >= 0, rect.height >= 0 else { throw .malformed("a rectangle turned inside out") }
    }

    static func check(slot: Int) throws(WireError) {
        guard (0..<WireLimits.slots).contains(slot) else { throw .malformed("a surface slot") }
    }
}
