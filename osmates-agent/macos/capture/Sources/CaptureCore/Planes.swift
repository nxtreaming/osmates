import Foundation

// A '420v' image as ScreenCaptureKit's surface lays it out: the Y plane, then the interleaved CbCr plane at half the
// rows, each with its own bytes a row.
public struct Planes {
    public let size: Size
    public let luma: UnsafeRawBufferPointer
    public let lumaStride: Int
    public let chroma: UnsafeRawBufferPointer
    public let chromaStride: Int

    // Nil when the planes are smaller than the size says.
    public init?(
        size: Size, luma: UnsafeRawBufferPointer, lumaStride: Int, chroma: UnsafeRawBufferPointer, chromaStride: Int
    ) {
        guard size.width.isMultiple(of: 2), size.height.isMultiple(of: 2), lumaStride >= size.width,
            chromaStride >= size.width, luma.count >= lumaStride * (size.height - 1) + size.width,
            chroma.count >= chromaStride * (size.height / 2 - 1) + size.width
        else { return nil }
        self.size = size
        self.luma = luma
        self.lumaStride = lumaStride
        self.chroma = chroma
        self.chromaStride = chromaStride
    }

    // A rect's pixels as the host reads them: its Y rows, then its CbCr rows, packed. The rect lies inside the image
    // with even edges.
    public func pixels(of rect: Rect) -> Data {
        precondition(
            [rect.x, rect.y, rect.width, rect.height].allSatisfy { $0.isMultiple(of: 2) } && rect.x >= 0 && rect.y >= 0
                && rect.x + rect.width <= size.width && rect.y + rect.height <= size.height)
        var pixels = Data(capacity: rect.bytes)
        guard let luma = luma.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let chroma = chroma.baseAddress?.assumingMemoryBound(to: UInt8.self)
        else { return pixels }
        for row in rect.y..<rect.y + rect.height {
            pixels.append(luma + row * lumaStride + rect.x, count: rect.width)
        }
        for row in rect.y / 2..<(rect.y + rect.height) / 2 {
            pixels.append(chroma + row * chromaStride + rect.x, count: rect.width)
        }
        return pixels
    }
}
