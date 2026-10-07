import Foundation

/// A virtual machine's display, measured in guest pixels.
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

/// A point on a virtual machine's display, in guest pixels from the top-left corner.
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

/// An image of a virtual machine's display, with one image pixel per guest pixel.
public struct Screenshot: Codable, Hashable, Sendable {
    /// The image in PNG format.
    public var png: Data
    public var width: Int
    public var height: Int

    public init(png: Data, width: Int, height: Int) {
        self.png = png
        self.width = width
        self.height = height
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
