import Foundation
import OSMatesDomain

// What a guest's screen source and the worker say on the capture connection, once `capture/open` switched it: a type
// byte, a 4-byte big-endian length and the fields. The guest is untrusted, so the worker's reader bounds every field
// and `CaptureStream` the order, and anything else closes the connection (ADR-0174, ADR-0103 `capture-frames`).
public enum CapturePixelFormat: UInt32, Hashable, Sendable, CaseIterable {
    // 4 bytes a pixel, blue first; the alpha byte is ignored.
    case bgra = 0x4247_5241
    // Video-range 4:2:0, the Y rows then the interleaved CbCr rows: 1.5 bytes a pixel, even sides.
    case yuv420v = 0x3432_3076

    public var name: String {
        switch self {
        case .bgra: "BGRA"
        case .yuv420v: "420v"
        }
    }

    public func bytes(width: Int, height: Int) -> Int {
        switch self {
        case .bgra: width * height * 4
        case .yuv420v: width * height * 3 / 2
        }
    }
}

public enum CaptureSource: UInt8, Hashable, Sendable, CaseIterable {
    case x11 = 1
    case wayland, macos, console
}

public struct CaptureFormat: Hashable, Sendable {
    // The pixels it sends.
    public var size: ViewPixels
    // The guest's mode before any fit, which places the image in the display.
    public var mode: ViewPixels
    public var pixelFormat: CapturePixelFormat
    public var source: CaptureSource

    public init(size: ViewPixels, mode: ViewPixels, pixelFormat: CapturePixelFormat, source: CaptureSource) {
        self.size = size
        self.mode = mode
        self.pixelFormat = pixelFormat
        self.source = source
    }
}

public struct CaptureRect: Hashable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    // Rows packed, as the format lays them out.
    public var pixels: Data

    public init(x: Int, y: Int, width: Int, height: Int, pixels: Data) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

public struct CaptureFrameEnd: Hashable, Sendable {
    public var sequence: UInt64
    public var isFull: Bool
    // The newest `full` the source had read before it read the image; 0 before any.
    public var token: UInt64

    public init(sequence: UInt64, isFull: Bool, token: UInt64) {
        self.sequence = sequence
        self.isFull = isFull
        self.token = token
    }
}

public enum CaptureMessage: Hashable, Sendable {
    // Guest to worker.
    case format(CaptureFormat)
    case rect(CaptureRect)
    case end(CaptureFrameEnd)
    case held(RemoteViewReason)
    // Worker to guest.
    case want(credits: Int)
    case full(token: UInt64)

    public enum Problem: Error, Hashable, Sendable {
        case tooLarge
        case malformed
    }

    public static let headerSize = 5
    // A rect's fields and 4 MiB of its pixels.
    public static let maximumPayload = 8 + (4 << 20)
    // A frame's rects, counted after a full frame's bands.
    public static let maximumRects = 1024
    // 64 MiB in 'BGRA'; a larger mode is the guest's `displayTooLarge`.
    public static let maximumPixels = 16_777_216
    public static let maximumCredits = 2

    var type: UInt8 {
        switch self {
        case .format: 0x01
        case .rect: 0x02
        case .end: 0x03
        case .held: 0x04
        case .want: 0x41
        case .full: 0x42
        }
    }

    public var isGuests: Bool { type < 0x40 }

    public var encoded: Data {
        var payload = WireWriter()
        switch self {
        case .format(let format):
            payload.uint16(UInt16(clamping: format.size.width))
            payload.uint16(UInt16(clamping: format.size.height))
            payload.uint16(UInt16(clamping: format.mode.width))
            payload.uint16(UInt16(clamping: format.mode.height))
            payload.uint32(format.pixelFormat.rawValue)
            payload.uint8(format.source.rawValue)
        case .rect(let rect):
            payload.uint16(UInt16(clamping: rect.x))
            payload.uint16(UInt16(clamping: rect.y))
            payload.uint16(UInt16(clamping: rect.width))
            payload.uint16(UInt16(clamping: rect.height))
            payload.append(rect.pixels)
        case .end(let end):
            payload.uint64(end.sequence)
            payload.uint8(end.isFull ? 1 : 0)
            payload.uint64(end.token)
        case .held(let reason):
            payload.uint8(reason.code)
        case .want(let credits):
            payload.uint8(UInt8(clamping: credits))
        case .full(let token):
            payload.uint64(token)
        }
        var message = WireWriter(capacity: Self.headerSize + payload.bytes.count)
        message.uint8(type)
        message.uint32(UInt32(clamping: payload.bytes.count))
        message.append(payload.bytes)
        return message.bytes
    }

    // Each field on its own; what a message means in the stream is `CaptureStream`'s.
    static func decode(type: UInt8, payload: Data) -> CaptureMessage? {
        var fields = WireReader(payload)
        let message: CaptureMessage?
        switch type {
        case 0x01:
            guard let width = fields.uint16(), let height = fields.uint16(), let modeWidth = fields.uint16(),
                let modeHeight = fields.uint16(), let pixelFormat = fields.uint32().flatMap(CapturePixelFormat.init),
                let source = fields.uint8().flatMap(CaptureSource.init)
            else { return nil }
            message = .format(
                CaptureFormat(
                    size: ViewPixels(width: Int(width), height: Int(height)),
                    mode: ViewPixels(width: Int(modeWidth), height: Int(modeHeight)), pixelFormat: pixelFormat,
                    source: source))
        case 0x02:
            guard let x = fields.uint16(), let y = fields.uint16(), let width = fields.uint16(),
                let height = fields.uint16()
            else { return nil }
            message = .rect(
                CaptureRect(x: Int(x), y: Int(y), width: Int(width), height: Int(height), pixels: fields.rest()))
        case 0x03:
            guard let sequence = fields.uint64(), let full = fields.uint8(), full <= 1, let token = fields.uint64()
            else { return nil }
            message = .end(CaptureFrameEnd(sequence: sequence, isFull: full == 1, token: token))
        case 0x04:
            guard let reason = fields.uint8().flatMap(RemoteViewReason.init(code:)), reason.isGuests else {
                return nil
            }
            message = .held(reason)
        case 0x41:
            guard let credits = fields.uint8(), (1...maximumCredits).contains(Int(credits)) else { return nil }
            message = .want(credits: Int(credits))
        case 0x42:
            guard let token = fields.uint64(), token > 0 else { return nil }
            message = .full(token: token)
        default:
            return nil
        }
        return fields.isAtEnd ? message : nil
    }
}

// Messages off the connection's bytes; a length past the cap is refused from its header.
public struct CaptureMessageReader: Sendable {
    private var buffer = Data()

    public init() {}

    public var waitingBytes: Int { buffer.count }

    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    public mutating func next() throws(CaptureMessage.Problem) -> CaptureMessage? {
        var header = WireReader(buffer)
        guard let type = header.uint8(), let length = header.uint32() else { return nil }
        guard Int(length) <= CaptureMessage.maximumPayload else { throw .tooLarge }
        guard header.remaining >= Int(length) else { return nil }
        let payload = header.bytes(Int(length)) ?? Data()
        buffer = header.rest()
        guard let message = CaptureMessage.decode(type: type, payload: payload) else { throw .malformed }
        return message
    }
}

// What a capture message means in its stream, and every rule it keeps on the worker's side.
public enum CaptureEvent: Hashable, Sendable {
    case format(CaptureFormat)
    case rect(CaptureRect)
    case frame(CaptureFrameEnd)
    case held(RemoteViewReason)
}

public enum CaptureViolation: Error, Hashable, Sendable, CustomStringConvertible {
    case notTheGuests
    case formatOutOfBounds
    case unexpected(String)
    case rectOutsideFormat
    case wrongByteCount
    case oddRect
    case tooManyRects
    case noCredit
    case sequenceOutOfOrder
    case tokenOutOfOrder
    case fullFrameNotWhole

    public var description: String {
        switch self {
        case .notTheGuests: "the guest sent a message only the worker sends"
        case .formatOutOfBounds: "the guest's format is outside the bounds"
        case .unexpected(let what): "the guest sent \(what) where the stream doesn't take it"
        case .rectOutsideFormat: "a rect lies outside the format"
        case .wrongByteCount: "a rect's bytes don't match its size"
        case .oddRect: "a 4:2:0 rect has an odd edge"
        case .tooManyRects: "a frame has more than \(CaptureMessage.maximumRects) rects"
        case .noCredit: "the guest sent a frame without a credit"
        case .sequenceOutOfOrder: "a frame's sequence doesn't follow the last"
        case .tokenOutOfOrder: "a frame names a full request not sent, or an older one than before"
        case .fullFrameNotWhole: "a full frame doesn't cover the whole image in bands"
        }
    }
}

public struct CaptureStream: Sendable {
    public let formats: Set<CapturePixelFormat>
    // The encode cap, which a source that scales fits its mode into.
    public let maximumPixels: Int

    public private(set) var format: CaptureFormat?
    public private(set) var credits = 0
    public private(set) var newestFull: UInt64 = 0
    public private(set) var isHeld = false
    private var lastToken: UInt64 = 0
    private var lastSequence: UInt64 = 0
    // The frame being received: its rects, and for a full one the rows its bands reached.
    private var rects = 0
    private var bandsReach: Int? = 0
    private var needsFullFrame = true

    public init(formats: Set<CapturePixelFormat>, maximumPixels: Int) {
        self.formats = formats
        self.maximumPixels = maximumPixels
    }

    // The worker gives credits; false past what may be out at once.
    public mutating func give(_ count: Int) -> Bool {
        guard count > 0, credits + count <= CaptureMessage.maximumCredits else { return false }
        credits += count
        return true
    }

    // The worker asks for everything at the next credit, under a new token.
    public mutating func askFull() -> UInt64 {
        newestFull += 1
        return newestFull
    }

    public mutating func take(_ message: CaptureMessage) throws(CaptureViolation) -> CaptureEvent {
        switch message {
        case .want, .full:
            throw .notTheGuests
        case .format(let format):
            guard rects == 0 else { throw .unexpected("a format inside a frame") }
            guard isWithinBounds(format) else { throw .formatOutOfBounds }
            self.format = format
            isHeld = false
            needsFullFrame = true
            return .format(format)
        case .held(let reason):
            guard rects == 0 else { throw .unexpected("held inside a frame") }
            isHeld = true
            return .held(reason)
        case .rect(let rect):
            guard let format, !isHeld else { throw .unexpected("a rect before a format") }
            if rects == 0 {
                guard credits > 0 else { throw .noCredit }
                bandsReach = 0
            }
            guard rects < CaptureMessage.maximumRects else { throw .tooManyRects }
            guard rect.width > 0, rect.height > 0, rect.x + rect.width <= format.size.width,
                rect.y + rect.height <= format.size.height
            else { throw .rectOutsideFormat }
            if format.pixelFormat == .yuv420v {
                guard [rect.x, rect.y, rect.width, rect.height].allSatisfy({ $0.isMultiple(of: 2) }) else {
                    throw .oddRect
                }
            }
            guard rect.pixels.count == format.pixelFormat.bytes(width: rect.width, height: rect.height) else {
                throw .wrongByteCount
            }
            rects += 1
            if let reach = bandsReach, rect.x == 0, rect.width == format.size.width, rect.y == reach {
                bandsReach = reach + rect.height
            } else {
                bandsReach = nil
            }
            return .rect(rect)
        case .end(let end):
            guard format != nil, !isHeld else { throw .unexpected("a frame's end before a format") }
            guard rects > 0 else { throw .unexpected("a frame without a rect") }
            guard end.sequence == lastSequence + 1 else { throw .sequenceOutOfOrder }
            guard end.token >= lastToken, end.token <= newestFull else { throw .tokenOutOfOrder }
            if end.isFull {
                guard bandsReach == format?.size.height else { throw .fullFrameNotWhole }
            } else if needsFullFrame {
                throw .unexpected("a partial frame after a format")
            }
            credits -= 1
            lastSequence = end.sequence
            lastToken = end.token
            rects = 0
            bandsReach = 0
            if end.isFull { needsFullFrame = false }
            return .frame(end)
        }
    }

    // Each side 64 to 8192, at most the canvas cap, a format the worker took; the size sent is the mode or the mode
    // fitted into the encode cap with even sides; 4:2:0 has even sides.
    func isWithinBounds(_ format: CaptureFormat) -> Bool {
        guard format.size.isWithinBounds, format.mode.isWithinBounds, formats.contains(format.pixelFormat),
            format.size.count <= CaptureMessage.maximumPixels
        else { return false }
        if format.pixelFormat == .yuv420v,
            !format.size.width.isMultiple(of: 2) || !format.size.height.isMultiple(of: 2)
        {
            return false
        }
        if format.size == format.mode { return true }
        let (size, mode) = (format.size, format.mode)
        let sameAspect = abs(size.width * mode.height - size.height * mode.width) <= 2 * max(mode.width, mode.height)
        return size.width < mode.width && size.height < mode.height && size.width.isMultiple(of: 2)
            && size.height.isMultiple(of: 2) && size.count <= maximumPixels && sameAspect
    }
}
