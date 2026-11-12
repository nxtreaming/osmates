import CoreGraphics
import Foundation
import OSMatesGPU
import Synchronization

// The GPU draws whether macOS draws the window or not, so the stream reads it at the size asked for, one read at a
// time, and only once it shows something new; a still scanout is noted as drawn without a read.
public final class ScanoutStream: Sendable {
    public struct Timing: Sendable {
        public var interval: Duration
        public var stillInterval: Duration

        public init(interval: Duration = .milliseconds(33), stillInterval: Duration = .milliseconds(500)) {
            self.interval = interval
            self.stillInterval = stillInterval
        }
    }

    // Where reads go, on `queue`, which also answers an update.
    public struct Delivery: Sendable {
        public var queue: DispatchQueue
        public var take: @Sendable (GPUPixels) -> Void
        public var noteStill: @Sendable () -> Void

        public init(
            queue: DispatchQueue, take: @escaping @Sendable (GPUPixels) -> Void,
            noteStill: @escaping @Sendable () -> Void
        ) {
            self.queue = queue
            self.take = take
            self.noteStill = noteStill
        }
    }

    private struct State {
        var width: Int
        var height: Int
        var isReading = false
        var isStopped = false
        // The scanout's generation the last read was of, and when the delivery last heard of it.
        var read: UInt64?
        var noted: ContinuousClock.Instant?
    }

    private let source: any ScanoutSource
    private let delivery: Delivery
    private let timing: Timing
    private let state: Mutex<State>
    private let timer: any DispatchSourceTimer

    public init(source: any ScanoutSource, width: Int, height: Int, timing: Timing = Timing(), delivery: Delivery) {
        self.source = source
        self.delivery = delivery
        self.timing = timing
        state = Mutex(State(width: width, height: height))
        timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "com.osmates.scanout.stream", qos: .userInitiated))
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
        let generation = source.generation
        let delivery = delivery
        state.withLock { state in
            guard !state.isStopped, !state.isReading else { return }
            guard state.read != generation else {
                guard state.noted.map({ now - $0 >= timing.stillInterval }) ?? true else { return }
                state.noted = now
                delivery.queue.async { delivery.noteStill() }
                return
            }
            state.isReading = true
            state.read = generation
            // Asked under the lock, so that an update's barrier on the GPU's thread comes after it.
            source.read(width: state.width, height: state.height) { [weak self] pixels in
                delivery.queue.async {
                    let isStopped = self?.state.withLock { state in
                        state.isReading = false
                        state.noted = .now
                        return state.isStopped
                    }
                    guard isStopped == false, let pixels else { return }
                    delivery.take(pixels)
                }
            }
        }
    }

    // Reads from now on are of `width` by `height`; `completion` once the reads of the size before are done.
    public func update(width: Int, height: Int, completion: @escaping @Sendable (Bool) -> Void) {
        let delivery = delivery
        state.withLock { state in
            state.width = width
            state.height = height
            state.read = nil
            source.afterQueuedWork { delivery.queue.async { completion(true) } }
        }
    }

    public func stop() {
        state.withLock { $0.isStopped = true }
        timer.cancel()
    }
}

extension GPUPixels {
    public var image: CGImage? {
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
