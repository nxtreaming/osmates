import Foundation

// A rectangle of the scanout's resource and the guest's cursor, in the guest's pixels; black without a scanout.
public struct GPUFrame: Equatable, Sendable {
    // The shape's resource and its top left corner on the scanout, as Linux and Windows drivers send it.
    public struct Cursor: Equatable, Sendable {
        public var resource: UInt32
        public var x: Int32
        public var y: Int32
        public var width: UInt32
        public var height: UInt32

        public init(resource: UInt32, x: Int32, y: Int32, width: UInt32, height: UInt32) {
            self.resource = resource
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public var scanout: GPUScanout?
    public var cursor: Cursor?
    // The scanout whose copy of a blob the renderer draws in place of a resource's texture.
    public var copy: Int?

    public init(scanout: GPUScanout? = nil, cursor: Cursor? = nil, copy: Int? = nil) {
        self.scanout = scanout
        self.cursor = cursor
        self.copy = copy
    }
}

// How a scanout's copy of a blob holds its pixels: four bytes each, in this order, the fourth alpha or nothing; or a
// 32-bit word each of red, green and blue in 10 bits from the lowest and alpha in the top 2.
public enum GPUPixelOrder: Sendable {
    case bgra
    case rgba
    case rgb10a2
}

extension GPURectangle {
    // A whole-number scale, as a Retina screen's, stays sharp with the nearest pixel; any other is filtered.
    public func scalesWhole(toWidth width: Int, height: Int) -> Bool {
        guard self.width > 0, self.height > 0, width > 0, height > 0 else { return false }
        let (across, down) = (Int(self.width), Int(self.height))
        return width % across == 0 && height % down == 0 && width / across == height / down
    }
}

// A cursor's shape as the guest set it on a scanout, its pixels premultiplied by their alpha, and its hot spot, in the
// guest's pixels (ADR-0226).
public struct GPUCursorShape: Sendable {
    public var pixels: GPUPixels
    public var hotX: Int
    public var hotY: Int

    public init(pixels: GPUPixels, hotX: Int, hotY: Int) {
        self.pixels = pixels
        self.hotX = hotX
        self.hotY = hotY
    }
}

// The display as the stream and screenshots read it: B8G8R8A8 rows from the top, of which the alpha byte means nothing.
public struct GPUPixels: Sendable {
    public var bytes: Data
    public var width: Int
    public var height: Int

    public init(bytes: Data, width: Int, height: Int) {
        self.bytes = bytes
        self.width = width
        self.height = height
    }

    public var bytesPerRow: Int { width * 4 }
}
