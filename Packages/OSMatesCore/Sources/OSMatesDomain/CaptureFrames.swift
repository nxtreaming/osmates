import Foundation

// The capture connection's values once the worker read them: what a guest's screen source sends, bounded by the
// guest agent's reader and `CaptureStream` before anything else sees them (ADR-0174 point 4).
public enum CaptureLimits {
    // 64 MiB in 'BGRA'; a larger mode is the guest's `displayTooLarge`.
    public static let maximumPixels = 16_777_216
    public static let maximumCredits = 2
}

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
    case wayland = 2
    case macos = 3
    case console = 4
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

// What a capture message means in its stream, once its rules held.
public enum CaptureEvent: Hashable, Sendable {
    case format(CaptureFormat)
    case rect(CaptureRect)
    case frame(CaptureFrameEnd)
    case held(RemoteViewReason)
}
