import CoreGraphics
import Foundation
import OSMatesDomain
import OSMatesGPU
@preconcurrency import ScreenCaptureKit
import Synchronization

// The GPU draws whether macOS draws the window or not, so the stream reads it, one read at a time.
final class ScanoutStream: FrameSource, Sendable {
    struct Timing: Sendable {
        var interval = Duration.milliseconds(33)
        var stillInterval = Duration.milliseconds(500)
    }

    private struct State {
        var width: Int
        var height: Int
        var isReading = false
        var isStopped = false
        // The display's generation the last read was of, and when the counter last heard of it.
        var read: UInt64?
        var noted: ContinuousClock.Instant?
    }

    private let gpu: VirglGPU
    private let frames: FrameCounter
    private let timing: Timing
    private let state: Mutex<State>
    private let timer: any DispatchSourceTimer

    init(gpu: VirglGPU, frames: FrameCounter, width: Int, height: Int, timing: Timing = Timing()) {
        self.gpu = gpu
        self.frames = frames
        self.timing = timing
        state = Mutex(State(width: width, height: height))
        timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "com.osmates.virtualization.scanout-stream", qos: .userInitiated))
        let interval = timing.interval.components
        timer.schedule(
            deadline: .now(),
            repeating: .nanoseconds(Int(interval.seconds) * 1_000_000_000 + Int(interval.attoseconds / 1_000_000_000)))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
    }

    deinit {
        timer.cancel()
    }

    private func tick(at now: ContinuousClock.Instant = .now) {
        let generation = gpu.generation
        let frames = frames
        state.withLock { state in
            guard !state.isStopped, !state.isReading else { return }
            guard state.read != generation else {
                guard state.noted.map({ now - $0 >= timing.stillInterval }) ?? true else { return }
                state.noted = now
                frames.queue.async { frames.noteDrawn(from: .stream) }
                return
            }
            state.isReading = true
            state.read = generation
            // Asked under the lock, so that an update's barrier on the GPU's thread comes after it.
            gpu.read(width: state.width, height: state.height) { [weak self] pixels in
                frames.queue.async {
                    let isStopped = self?.state.withLock { state in
                        state.isReading = false
                        state.noted = .now
                        return state.isStopped
                    }
                    guard isStopped == false, let pixels else { return }
                    frames.take(pixels, from: .stream)
                }
            }
        }
    }

    func update(_ configuration: SCStreamConfiguration, completion: @escaping @Sendable (Bool) -> Void) {
        let frames = frames
        state.withLock { state in
            state.width = configuration.width
            state.height = configuration.height
            state.read = nil
            gpu.afterQueuedWork { frames.queue.async { completion(true) } }
        }
    }

    func stop() {
        state.withLock { $0.isStopped = true }
        timer.cancel()
    }

    // One read for a capture or a thumbnail.
    static func read(_ gpu: VirglGPU, width: Int, height: Int) async throws -> GPUPixels {
        guard let pixels = await gpu.read(width: width, height: height) else {
            throw VirtualizationError.captureFailed("the GPU did not read its display")
        }
        return pixels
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

extension GPUPixels {
    var image: CGImage? {
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

extension DisplayStream.Sources {
    // The GPU's display at the size each configuration asks for, whether macOS draws the window or not.
    static func scanout(_ gpu: VirglGPU, timing: ScanoutStream.Timing = ScanoutStream.Timing()) -> Self {
        DisplayStream.Sources(
            startStream: { _, configuration, frames in
                ScanoutStream(
                    gpu: gpu, frames: frames, width: configuration.width, height: configuration.height, timing: timing)
            },
            capture: { _, configuration, epoch, frames in
                let pixels = try await ScanoutStream.read(gpu, width: configuration.width, height: configuration.height)
                frames.take(pixels, from: .capture(epoch))
            },
            thumbnail: { _, configuration in
                let pixels = try await ScanoutStream.read(gpu, width: configuration.width, height: configuration.height)
                guard let image = pixels.image else {
                    throw VirtualizationError.captureFailed("the GPU's display is not an image")
                }
                return Screenshot(png: try DisplayCapture.png(image), width: image.width, height: image.height)
            },
            isOnScreen: { _ in true })
    }
}
