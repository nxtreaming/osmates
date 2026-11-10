import CaptureCore
import CoreVideo
import Foundation

// A sample's '420v' surface, which the capture keeps until a newer one replaces it.
struct SurfaceImage: CaptureImage {
    let buffer: CVPixelBuffer

    var size: Size { Size(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)) }

    func pixels(of rects: [Rect]) -> [Data]? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            CVPixelBufferGetPlaneCount(buffer) == 2,
            CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
            let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)
        else { return nil }
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        guard
            let planes = Planes(
                size: size,
                luma: UnsafeRawBufferPointer(
                    start: luma, count: lumaStride * CVPixelBufferGetHeightOfPlane(buffer, 0)),
                lumaStride: lumaStride,
                chroma: UnsafeRawBufferPointer(
                    start: chroma, count: chromaStride * CVPixelBufferGetHeightOfPlane(buffer, 1)),
                chromaStride: chromaStride)
        else { return nil }
        return rects.map(planes.pixels(of:))
    }
}
