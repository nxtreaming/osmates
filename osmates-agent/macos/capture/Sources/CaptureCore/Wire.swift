import Foundation

// The capture connection's messages, as osmates-agent's capture_wire.rs sends them and the host's CaptureMessage reads
// them: a type byte, a 4-byte big-endian length, the fields (ADR-0174 point 4).
public enum Wire {
    public static let cell = 32
    public static let maximumRuns = 512
    public static let maximumBand = 4 << 20
    public static let maximumPixels = 16_777_216
    public static let sides = 64...8192
    public static let maximumCredits = 2

    // '420v' and the macOS source, the only ones this program sends.
    static let fourCC: UInt32 = 0x3432_3076
    static let source: UInt8 = 3

    static let format: UInt8 = 0x01
    static let rect: UInt8 = 0x02
    static let end: UInt8 = 0x03
    static let held: UInt8 = 0x04
    static let want: UInt8 = 0x41
    static let full: UInt8 = 0x42

    public static func formatMessage(size: Size, mode: Size) -> Data {
        var message = header(format, length: 13)
        for side in [size.width, size.height, mode.width, mode.height] {
            message.append(bigEndian: UInt16(side))
        }
        message.append(bigEndian: fourCC)
        message.append(source)
        return message
    }

    public static func rectHeader(_ rect: Rect, bytes: Int) -> Data {
        var message = header(self.rect, length: 8 + bytes)
        for value in [rect.x, rect.y, rect.width, rect.height] {
            message.append(bigEndian: UInt16(value))
        }
        return message
    }

    public static func endMessage(sequence: UInt64, isFull: Bool, token: UInt64) -> Data {
        var message = header(end, length: 17)
        message.append(bigEndian: sequence)
        message.append(isFull ? 1 : 0)
        message.append(bigEndian: token)
        return message
    }

    public static func heldMessage(_ reason: Held) -> Data {
        var message = header(held, length: 1)
        message.append(reason.rawValue)
        return message
    }

    static func header(_ type: UInt8, length: Int) -> Data {
        var message = Data([type])
        message.append(bigEndian: UInt32(length))
        return message
    }
}

// The reasons this program holds a view for, the codes of the host's RemoteViewReason.
public enum Held: UInt8, Sendable {
    case displayAsleep = 1
    case captureSuspended = 2
    case screenRecordingNotAllowed = 3
    case locked = 6
    case unsupportedFormat = 17
    case captureFailed = 19
}

public struct Size: Hashable, Sendable, CustomStringConvertible {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var pixels: Int { width * height }
    public var description: String { "\(width) x \(height)" }
}

public struct Rect: Hashable, Sendable {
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

    // A '420v' rect's bytes: the Y rows, then as many bytes again in half the rows for the interleaved CbCr.
    public var bytes: Int { width * height * 3 / 2 }
}

// What the worker says: credits, and full requests under a rising token.
public enum WorkerMessage: Hashable, Sendable {
    case want(Int)
    case full(UInt64)
}

public struct WorkerMessageError: Error, Hashable, Sendable, CustomStringConvertible {
    public let description: String
}

// The worker's messages off the connection's bytes; anything the connection doesn't carry is an error.
public struct WorkerMessageReader: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ bytes: Data) {
        buffer.append(bytes)
    }

    public mutating func next() throws(WorkerMessageError) -> WorkerMessage? {
        guard buffer.count >= 5 else { return nil }
        let start = buffer.startIndex
        let type = buffer[start]
        let length = buffer[start + 1..<start + 5].reduce(0) { $0 << 8 | Int($1) }
        switch (type, length) {
        case (Wire.want, 1), (Wire.full, 8): break
        default: throw WorkerMessageError(description: "a message the capture connection doesn't take")
        }
        guard buffer.count >= 5 + length else { return nil }
        let payload = buffer[start + 5..<start + 5 + length]
        buffer = Data(buffer[(start + 5 + length)...])
        if type == Wire.want {
            let credits = Int(payload[payload.startIndex])
            guard (1...Wire.maximumCredits).contains(credits) else {
                throw WorkerMessageError(description: "a want of other than 1 or 2 credits")
            }
            return .want(credits)
        }
        let token = payload.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard token > 0 else { throw WorkerMessageError(description: "a full request with token 0") }
        return .full(token)
    }
}

extension Data {
    mutating func append<Value: FixedWidthInteger>(bigEndian value: Value) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
