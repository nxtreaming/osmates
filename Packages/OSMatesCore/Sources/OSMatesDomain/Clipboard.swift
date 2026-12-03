import Foundation

// Which way a machine's clipboard meets the Mac's pasteboard (ADR-0045).
public enum ClipboardSharing: String, Codable, Hashable, Sendable, CaseIterable {
    case off
    case toGuest = "to-guest"
    case toMac = "to-mac"
    case both

    public var carriesToGuest: Bool { self == .toGuest || self == .both }
    public var carriesToMac: Bool { self == .toMac || self == .both }

    // What a machine made with the CLI or the app gets unless it says otherwise.
    public static func standard(for system: GuestOperatingSystem) -> ClipboardSharing {
        sharesWithTheMac(system) ? .both : .off
    }

    public func validate(for system: GuestOperatingSystem?) throws {
        guard self == .off || system.map(Self.sharesWithTheMac) == true else {
            throw ClipboardError.notOnThisGuest(system)
        }
    }

    // The agents of Windows, Linux and macOS watch, read and set the user's clipboard.
    public static func sharesWithTheMac(_ system: GuestOperatingSystem) -> Bool {
        switch system {
        case .windows, .linux, .macOS: true
        case .freeBSD: false
        }
    }
}

// Who put what the guest's clipboard holds there: a program in the guest, the host's tools or the Mac's pasteboard.
public enum ClipboardOrigin: String, Codable, Hashable, Sendable, CaseIterable {
    case guest, host, mac
}

public enum ClipboardPart: String, Codable, Hashable, Sendable, CaseIterable {
    case text, image, files

    // Linux's agent shares plain text only.
    public func crosses(_ system: GuestOperatingSystem?) -> Bool {
        system != .linux || self == .text
    }
}

public enum ClipboardDirection: String, Codable, Hashable, Sendable, CaseIterable {
    case toGuest = "to-guest"
    case toMac = "to-mac"
}

public enum ClipboardLimits {
    public static let maximumText = 16 << 20
    public static let maximumSide = 16384
    // Of 32-bit pixels.
    public static let maximumPixelBytes = 128 << 20
    // A larger PNG is left out, and the guest still gets the image's pixels.
    public static let maximumPNG = 64 << 20
    public static let maximumFiles = 1000
    public static let maximumFileBytes: UInt64 = 1 << 30
    public static let maximumStage = maximumText + maximumPixelBytes + maximumPNG
    // The paths of the files part, one a line.
    public static let maximumFileList = 16 << 20
    // A chunk of a part or of a stage, as of a file.
    public static let maximumChunk = GuestFile.maximumChunk

    public static func imageFits(width: Int, height: Int) -> Bool {
        (1...maximumSide).contains(width) && (1...maximumSide).contains(height)
            && width * height * 4 <= maximumPixelBytes
    }

    public static func filesFit(count: Int, bytes: UInt64) -> Bool {
        count <= maximumFiles && bytes <= maximumFileBytes
    }
}

// An image as a PNG, with the width and height its IHDR chunk gives.
public struct ClipboardImage: Codable, Hashable, Sendable {
    public var png: Data
    public var width: Int
    public var height: Int

    static let signature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    public init(png: Data) throws {
        let bytes = [UInt8](png.prefix(24))
        guard bytes.count == 24, Data(bytes[0..<8]) == Self.signature,
            bytes[8..<12] == [0, 0, 0, 13], Array(bytes[12..<16]) == Array("IHDR".utf8)
        else { throw ClipboardError.notAPNG }
        let integer = { (at: Int) in bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        width = integer(16)
        height = integer(20)
        guard width > 0, height > 0 else { throw ClipboardError.notAPNG }
        self.png = png
    }

    public func validate() throws {
        guard ClipboardLimits.imageFits(width: width, height: height) else {
            throw ClipboardError.imageTooLarge(width: width, height: height)
        }
    }
}

// What a clipboard holds that OSMates carries: plain text, an image and files. Rich text and HTML are left out.
public struct ClipboardContent: Codable, Hashable, Sendable {
    public var text: String?
    public var image: ClipboardImage?
    // Absolute paths, on the side the content is on.
    public var files: [String]?

    public init(text: String? = nil, image: ClipboardImage? = nil, files: [String]? = nil) {
        self.text = text
        self.image = image
        self.files = files
    }

    public var isEmpty: Bool { text == nil && image == nil && (files ?? []).isEmpty }

    public var parts: [ClipboardPart] {
        [text.map { _ in .text }, image.map { _ in .image }, files.map { _ in .files }].compactMap(\.self)
    }

    // With files on it, the text and the image that describe them are not carried.
    public var carried: ClipboardContent {
        guard let files, !files.isEmpty else { return self }
        return ClipboardContent(files: files)
    }

    // The text as long as it is with the guest's line ends. A PNG over its limit leaves the image in, whose pixels the
    // guest still gets.
    public func fitting(for system: GuestOperatingSystem?) -> (content: ClipboardContent, leftOut: [ClipboardLeftOut]) {
        var content = carried
        var leftOut: [ClipboardLeftOut] = []
        for part in content.parts where !part.crosses(system) {
            if part == .image { content.image = nil } else { content.files = nil }
            leftOut.append(ClipboardLeftOut(part, ClipboardError.textOnly(part).description))
        }
        if let text = content.text {
            let bytes = ClipboardText.guestLength(of: text, system: system)
            if bytes > ClipboardLimits.maximumText {
                content.text = nil
                leftOut.append(ClipboardLeftOut(.text, ClipboardError.textTooLarge(bytes: bytes).description))
            }
        }
        if let image = content.image, (try? image.validate()) == nil {
            content.image = nil
            leftOut.append(
                ClipboardLeftOut(
                    .image, ClipboardError.imageTooLarge(width: image.width, height: image.height).description))
        }
        if let files = content.files, files.count > ClipboardLimits.maximumFiles {
            content.files = nil
            leftOut.append(ClipboardLeftOut(.files, ClipboardError.tooManyFiles(files.count).description))
        }
        return (content, leftOut)
    }
}

public struct ClipboardLeftOut: Codable, Hashable, Sendable {
    public var part: ClipboardPart
    public var reason: String

    public init(_ part: ClipboardPart, _ reason: String) {
        self.part = part
        self.reason = reason
    }
}

// What the guest's clipboard holds now, as the agent tells it. A part over the limits has no digest.
public struct GuestClipboardState: Codable, Hashable, Sendable {
    public struct Text: Codable, Hashable, Sendable {
        // Of UTF-8.
        public var bytes: UInt64
        // The SHA-256 of the bytes, which the read checks.
        public var digest: String?

        public init(bytes: UInt64, digest: String?) {
            self.bytes = bytes
            self.digest = digest
        }
    }

    public struct Image: Codable, Hashable, Sendable {
        public var width: Int
        public var height: Int
        public var digest: String?

        public init(width: Int, height: Int, digest: String?) {
            self.width = width
            self.height = height
            self.digest = digest
        }
    }

    public struct Files: Codable, Hashable, Sendable {
        // Files and folders, each counted, up to just past the limit.
        public var count: Int
        public var bytes: UInt64
        // Of the paths, sizes and times of what the walk found, which tells one copy of files from another.
        public var digest: String?

        public init(count: Int, bytes: UInt64, digest: String?) {
            self.count = count
            self.bytes = bytes
            self.digest = digest
        }
    }

    // Changes with every change of the guest's clipboard, also the host's own.
    public var sequence: UInt64
    public var origin: ClipboardOrigin
    // Marked as a password manager marks what it copies.
    public var isConcealed: Bool
    // The user signed in at the screen, whose clipboard it is.
    public var user: String
    // Where that user's guest keeps the files the host copies in.
    public var folder: String
    public var text: Text?
    public var image: Image?
    public var files: Files?

    public init(
        sequence: UInt64, origin: ClipboardOrigin, isConcealed: Bool = false, user: String, folder: String,
        text: Text? = nil, image: Image? = nil, files: Files? = nil
    ) {
        self.sequence = sequence
        self.origin = origin
        self.isConcealed = isConcealed
        self.user = user
        self.folder = folder
        self.text = text
        self.image = image
        self.files = files
    }

    public var parts: [ClipboardPart] {
        [text.map { _ in .text }, image.map { _ in .image }, files.map { _ in .files }].compactMap(\.self)
    }

    public func digest(of part: ClipboardPart) -> String? {
        switch part {
        case .text: text?.digest
        case .image: image?.digest
        case .files: files?.digest
        }
    }

    // The parts within the limits, and why the others are left out.
    public func fitting() -> (parts: [ClipboardPart], leftOut: [ClipboardLeftOut]) {
        var parts: [ClipboardPart] = []
        var leftOut: [ClipboardLeftOut] = []
        if let text {
            if text.digest != nil, text.bytes <= UInt64(ClipboardLimits.maximumText) {
                parts.append(.text)
            } else {
                leftOut.append(
                    ClipboardLeftOut(.text, ClipboardError.textTooLarge(bytes: Int(clamping: text.bytes)).description))
            }
        }
        if let image {
            if image.digest != nil, ClipboardLimits.imageFits(width: image.width, height: image.height) {
                parts.append(.image)
            } else {
                leftOut.append(
                    ClipboardLeftOut(
                        .image, ClipboardError.imageTooLarge(width: image.width, height: image.height).description))
            }
        }
        if let files {
            if !ClipboardLimits.filesFit(count: files.count, bytes: files.bytes) {
                leftOut.append(
                    ClipboardLeftOut(
                        .files, ClipboardError.filesTooLarge(count: files.count, bytes: files.bytes).description))
            } else if files.digest == nil {
                leftOut.append(ClipboardLeftOut(.files, ClipboardError.filesNotListed.description))
            } else {
                parts.append(.files)
            }
        }
        return (parts, leftOut)
    }

    // What crosses to the Mac of what fits: Linux's text alone.
    public func fitting(for system: GuestOperatingSystem?) -> (parts: [ClipboardPart], leftOut: [ClipboardLeftOut]) {
        let (parts, leftOut) = fitting()
        let refused = parts.filter { !$0.crosses(system) }
        return (
            parts.filter { $0.crosses(system) },
            leftOut + refused.map { ClipboardLeftOut($0, ClipboardError.textOnly($0).description) }
        )
    }

    // The guest is untrusted: a state that could not be the agent's closes the connection.
    public func validate() throws {
        guard GuestFile.isWindowsPath(folder) || folder.hasPrefix("/"), !folder.contains("\0") else {
            throw ClipboardError.malformed("the staging folder \(GuestText.quoted(folder)) is not an absolute path")
        }
        guard (1...256).contains(user.utf8.count), !user.unicodeScalars.contains(where: GuestText.isControl)
        else { throw ClipboardError.malformed("the user at the screen is not 1 to 256 printable characters") }
        for digest in [text?.digest, image?.digest, files?.digest].compactMap(\.self) {
            guard Self.isDigest(digest) else { throw ClipboardError.malformed("a digest is not SHA-256") }
        }
        if let image, image.width < 1 || image.height < 1 {
            throw ClipboardError.malformed("an image of \(image.width) x \(image.height) pixels")
        }
        if let files, files.count < 1 {
            throw ClipboardError.malformed("a files part without files")
        }
    }

    // What came from the Mac, or what a password manager marked, is not read to agents and the CLI; nil for the rest.
    public var withholding: String? {
        if origin == .mac { return "what was pasted from the Mac" }
        if isConcealed { return "content a program marked as concealed, as password managers do" }
        return nil
    }

    // Which parts there are, without their sizes or digests, which tell something of a password.
    public var withheld: GuestClipboardState {
        var state = self
        state.text = text.map { _ in Text(bytes: 0, digest: nil) }
        state.image = image.map { _ in Image(width: 0, height: 0, digest: nil) }
        state.files = files.map { _ in Files(count: 0, bytes: 0, digest: nil) }
        return state
    }

    public static func isDigest(_ text: String) -> Bool {
        text.isASCIIHex(count: 64, allowingUppercase: false)
    }
}

// Every chunk of one part carries the guest's digest of it.
public struct ClipboardChunk: Codable, Hashable, Sendable {
    public var total: UInt64
    public var digest: String
    public var data: Data

    public init(total: UInt64, digest: String, data: Data) {
        self.total = total
        self.digest = digest
        self.data = data
    }
}

// The bytes a client puts together for a set through osmatesd, written in chunks at their offsets in any order.
public struct ClipboardStage: Hashable, Sendable {
    public let number: UInt64
    public private(set) var data: Data
    private var filled: [Range<UInt64>] = []

    public init(number: UInt64, total: UInt64) throws {
        guard total <= UInt64(ClipboardLimits.maximumStage) else {
            throw ClipboardError.malformed("a stage is at most \(ClipboardLimits.maximumStage) bytes")
        }
        self.number = number
        data = Data(count: Int(total))
    }

    public var total: UInt64 { UInt64(data.count) }

    public var isComplete: Bool { filled.reduce(0) { $0 + $1.count } == data.count }

    public mutating func write(_ chunk: Data, at offset: UInt64) throws {
        let (end, overflow) = offset.addingReportingOverflow(UInt64(chunk.count))
        guard !chunk.isEmpty, !overflow, end <= total else {
            throw ClipboardError.malformed("a chunk runs past the stage")
        }
        let range = offset..<end
        guard !filled.contains(where: { $0.overlaps(range) }) else {
            throw ClipboardError.malformed("a chunk overlaps one before it")
        }
        data.replaceSubrange(Int(offset)..<Int(end), with: chunk)
        filled.append(range)
    }

    public func bytes(_ range: ClipboardRange) throws -> Data {
        guard let end = range.end, end <= total else { throw ClipboardError.malformed("a range runs past the stage") }
        return data.subdata(in: Int(range.offset)..<Int(end))
    }
}

public struct ClipboardRange: Codable, Hashable, Sendable {
    public var offset: UInt64
    public var length: UInt64

    public init(offset: UInt64, length: UInt64) {
        self.offset = offset
        self.length = length
    }

    public var end: UInt64? {
        let (end, overflow) = offset.addingReportingOverflow(length)
        return overflow ? nil : end
    }
}

// Ranges of the staged bytes, which hold UTF-8 text and a PNG, and paths in the guest.
public struct ClipboardSet: Codable, Hashable, Sendable {
    public var stage: UInt64?
    public var text: ClipboardRange?
    public var png: ClipboardRange?
    public var files: [String]?
    public var origin: ClipboardOrigin
    public var isConcealed: Bool

    public init(
        stage: UInt64? = nil, text: ClipboardRange? = nil, png: ClipboardRange? = nil, files: [String]? = nil,
        origin: ClipboardOrigin = .host, isConcealed: Bool = false
    ) {
        self.stage = stage
        self.text = text
        self.png = png
        self.files = files
        self.origin = origin
        self.isConcealed = isConcealed
    }

    public func validate() throws {
        guard origin != .guest else { throw ClipboardError.malformed("the host's content is of origin host or mac") }
        if let text, text.length > UInt64(ClipboardLimits.maximumText) {
            throw ClipboardError.textTooLarge(bytes: Int(clamping: text.length))
        }
        if let png, png.length > UInt64(ClipboardLimits.maximumPNG) {
            throw ClipboardError.pngTooLarge(bytes: Int(clamping: png.length))
        }
        if let files {
            guard files.count <= ClipboardLimits.maximumFiles else { throw ClipboardError.tooManyFiles(files.count) }
            for path in files {
                try GuestFile.validate(path: path)
                guard !path.unicodeScalars.contains(where: GuestText.isControl) else {
                    throw ClipboardError.malformed("\(path.debugDescription) has a control character")
                }
            }
        }
        if [text, png].contains(where: { ($0?.length ?? 0) > 0 }), stage == nil {
            throw ClipboardError.malformed("the set names bytes but no stage")
        }
    }
}

// A Mac name as the agent's archive writes it in Windows, with : * ? " < > | as _ as Windows' tar has them.
// Windows holds no backslash or control character in a name, no dot or space at its end, and no device name.
public enum WindowsFileName {
    static let replaced = Set(":*?\"<>|".unicodeScalars)
    static let devices = Set(
        ["CON", "PRN", "AUX", "NUL"] + ["COM", "LPT"].flatMap { name in "123456789¹²³".map { name + String($0) } })

    public static func of(_ name: String) throws -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            guard scalar != "\\", !GuestText.isControl(scalar) else {
                throw ClipboardError.notAWindowsName(name)
            }
            scalars.append(replaced.contains(scalar) ? "_" : scalar)
        }
        // Composed, as Windows' programs write names; a Mac may give them decomposed.
        let mapped = String(scalars).precomposedStringWithCanonicalMapping
        let stem = mapped.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        guard let last = mapped.last, last != ".", last != " ", !devices.contains(stem.uppercased()) else {
            throw ClipboardError.notAWindowsName(name)
        }
        return mapped
    }
}

// Line ends as the destination has them: CR-LF in Windows, LF elsewhere. A lone CR stays.
public enum ClipboardText {
    public static func forGuest(_ text: String, system: GuestOperatingSystem?) -> String {
        guard system == .windows else { return text }
        var converted = ""
        converted.reserveCapacity(text.utf8.count)
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if scalar == "\n", previous != "\r" {
                converted.unicodeScalars.append("\r")
            }
            converted.unicodeScalars.append(scalar)
            previous = scalar
        }
        return converted
    }

    // The UTF-8 bytes of `forGuest`, without converting.
    public static func guestLength(of text: String, system: GuestOperatingSystem?) -> Int {
        guard system == .windows else { return text.utf8.count }
        var length = 0
        var previous: UInt8 = 0
        for byte in text.utf8 {
            length += byte == 0x0A && previous != 0x0D ? 2 : 1
            previous = byte
        }
        return length
    }

    public static func forMac(_ text: String, system: GuestOperatingSystem?) -> String {
        guard system == .windows else { return text }
        var converted = ""
        converted.reserveCapacity(text.utf8.count)
        var pendingReturn = false
        for scalar in text.unicodeScalars {
            if pendingReturn, scalar != "\n" {
                converted.unicodeScalars.append("\r")
            }
            pendingReturn = scalar == "\r"
            if !pendingReturn {
                converted.unicodeScalars.append(scalar)
            }
        }
        if pendingReturn {
            converted.unicodeScalars.append("\r")
        }
        return converted
    }
}

public struct ClipboardTransfer: Codable, Hashable, Sendable {
    public var direction: ClipboardDirection
    public var parts: [ClipboardPart]
    public var bytes: UInt64
    public var leftOut: [ClipboardLeftOut]
    public var date: Date

    public init(
        direction: ClipboardDirection, parts: [ClipboardPart], bytes: UInt64, leftOut: [ClipboardLeftOut] = [],
        date: Date = .now
    ) {
        self.direction = direction
        self.parts = parts
        self.bytes = bytes
        self.leftOut = leftOut
        self.date = date
    }
}

public enum ClipboardChannel: Codable, Hashable, Sendable {
    case off
    case connecting
    case ready(user: String)
    case waitingForSignIn
    // Windows keeps the user's clipboard from the agent until the screen is unlocked.
    case locked(user: String)
    case unavailable(String)
    case copying(ClipboardDirection, fraction: Double?)
    case failed(String)

    public var isReady: Bool {
        if case .ready = self { true } else { false }
    }
}

public struct ClipboardStatus: Codable, Hashable, Sendable {
    public var sharing: ClipboardSharing
    public var channel: ClipboardChannel
    public var lastCarry: ClipboardTransfer?

    public init(sharing: ClipboardSharing, channel: ClipboardChannel, lastCarry: ClipboardTransfer? = nil) {
        self.sharing = sharing
        self.channel = channel
        self.lastCarry = lastCarry
    }

    // ⌘V in the machine's window is Edit > Paste, and the guest's own again once its agent said it cannot share, as a
    // Linux agent without wl-clipboard or xclip does.
    public var takesMacPaste: Bool {
        guard sharing.carriesToGuest else { return false }
        if case .unavailable = channel { return false }
        return true
    }
}

public enum ClipboardError: Error, Hashable, Sendable {
    case notOnThisGuest(GuestOperatingSystem?)
    case notAPNG
    case textTooLarge(bytes: Int)
    case imageTooLarge(width: Int, height: Int)
    case pngTooLarge(bytes: Int)
    case tooManyFiles(Int)
    case filesTooLarge(count: Int, bytes: UInt64)
    case filesNotListed
    // A Linux guest's image or files.
    case textOnly(ClipboardPart)
    case notAWindowsName(String)
    case malformed(String)
}

extension ClipboardError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notOnThisGuest:
            "Only Windows, Linux and macOS guests share their clipboard with the Mac."
        case .notAPNG:
            "The image is not a PNG."
        case .textTooLarge(let bytes):
            "The text is \(bytes) bytes, over the clipboard's \(ClipboardLimits.maximumText >> 20) MiB; copy it as a "
                + "file instead."
        case .imageTooLarge(let width, let height):
            "The image is \(width) x \(height) pixels, over the clipboard's \(ClipboardLimits.maximumSide) pixels a "
                + "side and \(ClipboardLimits.maximumPixelBytes >> 20) MiB; copy it as a file instead."
        case .pngTooLarge(let bytes):
            "The PNG is \(bytes) bytes, over the clipboard's \(ClipboardLimits.maximumPNG >> 20) MiB."
        case .tooManyFiles(let count):
            "\(count) files are more than the clipboard's \(ClipboardLimits.maximumFiles); copy them as files "
                + "instead."
        case .filesTooLarge(let count, let bytes):
            "The files are \(count == 1 ? "1 item" : "\(count) items") of \(bytes) bytes, over the clipboard's "
                + "\(ClipboardLimits.maximumFiles) items and \(ClipboardLimits.maximumFileBytes >> 30) GiB; copy them "
                + "as files instead."
        case .filesNotListed:
            "The guest could not list every file, as in a folder its user cannot open; copy them as files "
                + "instead."
        case .textOnly(.files):
            "Linux guests share only plain text on the clipboard; copy the files between the Mac and the machine "
                + "instead."
        case .textOnly:
            "Linux guests share only plain text on the clipboard; save the image as a file and copy that instead."
        case .notAWindowsName(let name):
            "\(name.debugDescription) cannot be a file name in Windows; rename it on the Mac first."
        case .malformed(let reason):
            "The clipboard's content does not fit the protocol: \(reason)."
        }
    }
}

extension ClipboardChannel: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case off, connecting, ready, waitingForSignIn, locked, unavailable, copying, failed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .off: .off
        case .connecting: .connecting
        case .ready: .ready
        case .waitingForSignIn: .waitingForSignIn
        case .locked: .locked
        case .unavailable: .unavailable
        case .copying: .copying
        case .failed: .failed
        }
    }
}

extension ClipboardChannel {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .off: self = .off
        case .connecting: self = .connecting
        case .ready: self = .ready(user: try coded.value("user"))
        case .waitingForSignIn: self = .waitingForSignIn
        case .locked: self = .locked(user: try coded.value("user"))
        case .unavailable: self = .unavailable(try coded.value("reason"))
        case .copying: self = .copying(try coded.value("direction"), fraction: try coded.optional("fraction"))
        case .failed: self = .failed(try coded.value("reason"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .off, .connecting, .waitingForSignIn: try CaseEncoder.name(encodedCase, to: encoder)
        case .ready(let user):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(user, "user")
        case .locked(let user):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(user, "user")
        case .unavailable(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .copying(let direction, let fraction):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(direction, "direction")
            try values.encodeIfPresent(fraction, "fraction")
        case .failed(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}
