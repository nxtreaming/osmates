import Foundation

// A virtual machine's display, measured in guest pixels.
public struct DisplaySpec: Codable, Hashable, Sendable {
    public static let supportedSizes = 320...8192

    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public func validate() throws {
        guard Self.supportedSizes.contains(width), Self.supportedSizes.contains(height) else {
            throw DisplayError.unsupportedSize(width: width, height: height)
        }
    }

    public func contains(_ point: DisplayPoint) -> Bool {
        (0..<width).contains(point.x) && (0..<height).contains(point.y)
    }
}

// A point on a virtual machine's display, in guest pixels from the top-left corner.
public struct DisplayPoint: Codable, Hashable, Sendable, CustomStringConvertible {
    public var x: Int
    public var y: Int

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }

    public var description: String {
        "(\(x), \(y))"
    }
}

// An image of a virtual machine's display, with one image pixel per guest pixel.
public struct Screenshot: Codable, Hashable, Sendable {
    // The image in PNG format.
    public var png: Data
    public var width: Int
    public var height: Int
    // The display's frame when the image was taken.
    public var frame: UInt64

    public init(png: Data, width: Int, height: Int, frame: UInt64 = 0) {
        self.png = png
        self.width = width
        self.height = height
        self.frame = frame
    }
}

// Frames count every change to what the display shows, the pointer included, from the machine's start; a restarted
// machine counts from zero again.
public struct DisplayState: Codable, Hashable, Sendable {
    public var frame: UInt64
    public var width: Int
    public var height: Int
    // Where input last put the pointer, or where the guest last drew it.
    public var pointer: DisplayPoint?

    public init(frame: UInt64, width: Int, height: Int, pointer: DisplayPoint? = nil) {
        self.frame = frame
        self.width = width
        self.height = height
        self.pointer = pointer
    }
}

public enum DisplayCondition: Codable, Hashable, Sendable {
    // A frame after this one.
    case changed(since: UInt64)
    // No new frame for this long.
    case stable(quiet: Duration)
}

// Whether a frame's pixels differ from the frame before, and the newest pixels. The first frame is the baseline.
// Every byte is compared, with memcmp and memcpy at memory speed, so that no change is missed.
public struct FrameChange: Sendable {
    public private(set) var pixels: Data?

    public init() {}

    public mutating func update(_ frame: UnsafeRawBufferPointer) -> Bool {
        guard let base = frame.baseAddress else { return false }
        guard pixels?.count == frame.count else {
            let isBaseline = pixels == nil
            pixels = Data(bytes: base, count: frame.count)
            return !isBaseline
        }
        let same = pixels?.withUnsafeBytes { memcmp($0.baseAddress, base, frame.count) == 0 } ?? false
        if !same {
            pixels?.withUnsafeMutableBytes { $0.copyMemory(from: frame) }
        }
        return !same
    }
}

public struct DisplayWait: Codable, Hashable, Sendable {
    public var state: DisplayState
    // False when the time ran out first.
    public var isSatisfied: Bool

    public init(state: DisplayState, isSatisfied: Bool) {
        self.state = state
        self.isSatisfied = isSatisfied
    }
}

public enum DisplayError: Error, Hashable, Sendable {
    case unsupportedSize(width: Int, height: Int)
}

extension DisplayError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unsupportedSize(let width, let height):
            "A \(width) x \(height) display is not supported; each side must be within \(DisplaySpec.supportedSizes)."
        }
    }
}

// A line of text on the screen, as text recognition found it, with its box in the image's pixels from the top-left
// corner.
public struct ScreenText: Codable, Hashable, Sendable {
    public var text: String
    // From 0 to 1.
    public var confidence: Double
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(text: String, confidence: Double, x: Int, y: Int, width: Int, height: Int) {
        self.text = text
        self.confidence = confidence
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}
