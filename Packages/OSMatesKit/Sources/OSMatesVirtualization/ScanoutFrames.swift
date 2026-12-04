import CoreGraphics
import Foundation
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
@preconcurrency import ScreenCaptureKit

extension ScanoutStream: FrameSource {
    func update(_ configuration: SCStreamConfiguration, completion: @escaping @Sendable (Bool) -> Void) {
        update(width: configuration.width, height: configuration.height, completion: completion)
    }
}

extension FrameCounter {
    func take(_ pixels: GPUPixels, from origin: Origin) {
        pixels.bytes.withUnsafeBytes { bytes in
            take(
                bytes, geometry: (width: pixels.width, height: pixels.height, bytesPerRow: pixels.bytesPerRow),
                from: origin)
        }
    }
}

extension DisplayStream.Sources {
    // A scanout of the GPU at the size each configuration asks for, whether macOS draws the window or not.
    static func scanout(_ gpu: any ScanoutSource, timing: ScanoutStream.Timing = ScanoutStream.Timing()) -> Self {
        DisplayStream.Sources(
            startStream: { _, configuration, frames in
                ScanoutStream(
                    source: gpu, width: configuration.width, height: configuration.height, timing: timing,
                    delivery: ScanoutStream.Delivery(
                        queue: frames.queue, take: { frames.take($0, from: .stream) },
                        noteStill: { frames.noteDrawn(from: .stream) }))
            },
            capture: { _, configuration, epoch, frames in
                let pixels = try await read(gpu, width: configuration.width, height: configuration.height)
                frames.take(pixels, from: .capture(epoch))
            },
            thumbnail: { _, configuration in
                let pixels = try await read(gpu, width: configuration.width, height: configuration.height)
                guard let image = pixels.image else {
                    throw VirtualizationError.captureFailed("the GPU's display is not an image")
                }
                return Screenshot(png: try DisplayCapture.png(image), width: image.width, height: image.height)
            },
            isOnScreen: { _ in true })
    }

    // One read for a capture or a thumbnail.
    private static func read(_ gpu: any ScanoutSource, width: Int, height: Int) async throws -> GPUPixels {
        guard let pixels = await gpu.read(width: width, height: height) else {
            throw VirtualizationError.captureFailed("the GPU did not read its display")
        }
        return pixels
    }
}
