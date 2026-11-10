import CoreGraphics
import CoreVideo
import Foundation
import OSMatesDomain

// One machine's canvas for its views: an IOSurface-backed pixel buffer of the source's format, at most 16,777,216
// pixels, changed and read on one serial queue, so a view's transfer never reads half a frame (ADR-0174 point 8).
//
// @unchecked: `buffer` is read and written on `queue` alone.
public final class ViewCanvasBuffer: ViewCanvas, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.osmates.OSMates.view-canvas")
    private var buffer: CVPixelBuffer?

    public init() {}

    public func withCanvas<Result>(_ body: (CVPixelBuffer) throws -> Result) rethrows -> Result? {
        try queue.sync {
            guard let buffer else { return nil }
            return try body(buffer)
        }
    }

    public var size: ViewPixels? {
        queue.sync {
            buffer.map { ViewPixels(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0)) }
        }
    }

    // A new, empty canvas of the format's size, which waits for a full frame; false when none could be made.
    @discardableResult
    public func reset(to size: ViewPixels, format: CapturePixelFormat) -> Bool {
        let made = Self.make(size, format: format)
        queue.sync { buffer = made }
        return made != nil
    }

    // A frame's rects at once, so a transfer sees the frame before them or after them, never between.
    public func apply(_ rects: [CaptureRect], format: CapturePixelFormat) {
        queue.sync {
            guard let buffer else { return }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            for rect in rects {
                Self.copy(rect, format: format, into: buffer)
            }
        }
    }

    // An engine's frame, drawn whole; the canvas takes the image's size.
    @discardableResult
    public func draw(_ image: CGImage) -> Bool {
        let size = ViewPixels(width: image.width, height: image.height)
        return queue.sync {
            if buffer.map({ CVPixelBufferGetWidth($0) != size.width || CVPixelBufferGetHeight($0) != size.height })
                ?? true
            {
                buffer = Self.make(size, format: .bgra)
            }
            guard let buffer else { return false }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard
                let context = CGContext(
                    data: CVPixelBufferGetBaseAddress(buffer), width: size.width, height: size.height,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                    space: Self.sRGB,
                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
            return true
        }
    }

    public func clear() {
        queue.sync { buffer = nil }
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static func make(_ size: ViewPixels, format: CapturePixelFormat) -> CVPixelBuffer? {
        guard size.isWithinBounds, size.count <= CaptureLimits.maximumPixels else { return nil }
        let type =
            switch format {
            case .bgra: kCVPixelFormatType_32BGRA
            case .yuv420v: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            }
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()]
        var made: CVPixelBuffer?
        guard
            CVPixelBufferCreate(nil, size.width, size.height, type, attributes as CFDictionary, &made)
                == kCVReturnSuccess, let made
        else { return nil }
        // BT.709 for the guest's 4:2:0, sRGB for its BGRA, as the transfer to the encoder reads them.
        CVBufferSetAttachment(
            made, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        switch format {
        case .yuv420v:
            CVBufferSetAttachment(
                made, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(
                made, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        case .bgra:
            CVBufferSetAttachment(
                made, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            CVBufferSetAttachment(made, kCVImageBufferCGColorSpaceKey, sRGB, .shouldPropagate)
        }
        return made
    }

    // CaptureStream checked the rect against the format, and the canvas has the format's size.
    private static func copy(_ rect: CaptureRect, format: CapturePixelFormat, into buffer: CVPixelBuffer) {
        guard rect.x + rect.width <= CVPixelBufferGetWidth(buffer),
            rect.y + rect.height <= CVPixelBufferGetHeight(buffer)
        else { return }
        rect.pixels.withUnsafeBytes { source in
            guard let base = source.baseAddress else { return }
            switch format {
            case .bgra:
                guard let destination = CVPixelBufferGetBaseAddress(buffer) else { return }
                copyRows(
                    from: base, rowBytes: rect.width * 4, rows: rect.height,
                    to: destination + rect.y * CVPixelBufferGetBytesPerRow(buffer) + rect.x * 4,
                    stride: CVPixelBufferGetBytesPerRow(buffer))
            case .yuv420v:
                guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                    let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)
                else { return }
                let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
                let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
                copyRows(
                    from: base, rowBytes: rect.width, rows: rect.height,
                    to: luma + rect.y * lumaStride + rect.x, stride: lumaStride)
                copyRows(
                    from: base + rect.width * rect.height, rowBytes: rect.width, rows: rect.height / 2,
                    to: chroma + (rect.y / 2) * chromaStride + rect.x, stride: chromaStride)
            }
        }
    }

    private static func copyRows(
        from source: UnsafeRawPointer, rowBytes: Int, rows: Int, to destination: UnsafeMutableRawPointer, stride: Int
    ) {
        for row in 0..<rows {
            (destination + row * stride).copyMemory(from: source + row * rowBytes, byteCount: rowBytes)
        }
    }
}
