import AVFoundation
import CoreMedia
import Foundation
import OSMatesApplication
import OSMatesDomain

// The renderer's own queue, before macOS 27 gave the synchronizer a receiver (ADR-0219): a hand-over waits while the
// renderer is not ready for more, a decode failure since the one before comes back with the next, and the renderer's
// notifications are the decoder's trouble.
actor EnqueuedFrames: ShownFrames {
    // AVQueuedSampleBufferRendering's enqueue, flush, status and readiness are made for a client's own queue; this
    // actor alone calls them.
    private struct Renderer: @unchecked Sendable {
        let renderer: AVSampleBufferVideoRenderer
    }

    private static let readiness = DispatchQueue(label: "com.osmates.video.readiness", qos: .userInitiated)

    private let renderer: Renderer
    private let synchronizer: AVSampleBufferRenderSynchronizer
    private var troubles: AsyncStream<DecoderTrouble>.Continuation?
    private var observers: [any NSObjectProtocol] = []
    // A flush cancels the hand-over that waits.
    private var flushes = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private var failuresSinceAdmission = 0

    private init(renderer: Renderer, synchronizer: AVSampleBufferRenderSynchronizer) {
        self.renderer = renderer
        self.synchronizer = synchronizer
    }

    @MainActor
    static func showing(in layer: AVSampleBufferDisplayLayer) -> EnqueuedFrames {
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let renderer = layer.sampleBufferRenderer
        synchronizer.addRenderer(renderer)
        synchronizer.rate = 1
        return EnqueuedFrames(renderer: Renderer(renderer: renderer), synchronizer: synchronizer)
    }

    func admit(_ frame: ViewFrame, format: ViewStreamFormat) async -> FrameAdmission {
        listen()
        let video = renderer.renderer
        guard !needsFlush else { return .needsFlush }
        let flush = flushes
        if !video.isReadyForMoreMediaData {
            await untilReady()
            guard flush == flushes else { return .flushed }
            guard !needsFlush else { return .needsFlush }
        }
        guard let sample = ViewSamples.sample(of: frame, format: format, at: synchronizer.currentTime()) else {
            return .needsFlush
        }
        video.enqueue(sample)
        let failed = failuresSinceAdmission > 0
        failuresSinceAdmission = 0
        guard !needsFlush else { return .needsFlush }
        return failed ? .admittedWithDecodeFailures : .admitted
    }

    func flush() async {
        flushes += 1
        failuresSinceAdmission = 0
        renderer.renderer.stopRequestingMediaData()
        renderer.renderer.flush()
        waiting?.resume()
        waiting = nil
    }

    func trouble() -> AsyncStream<DecoderTrouble> {
        let (stream, continuation) = AsyncStream.makeStream(of: DecoderTrouble.self)
        troubles?.finish()
        troubles = continuation
        return stream
    }

    // The window closed: the synchronizer stops.
    func end() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        troubles?.finish()
        troubles = nil
        renderer.renderer.stopRequestingMediaData()
        waiting?.resume()
        waiting = nil
        synchronizer.rate = 0
    }

    private var needsFlush: Bool {
        renderer.renderer.requiresFlushToResumeDecoding || renderer.renderer.status == .failed
    }

    private func untilReady() async {
        await withCheckedContinuation { continuation in
            waiting = continuation
            renderer.renderer.requestMediaDataWhenReady(on: Self.readiness) { [weak self] in
                Task { await self?.ready() }
            }
        }
    }

    private func ready() {
        renderer.renderer.stopRequestingMediaData()
        waiting?.resume()
        waiting = nil
    }

    private func listen() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(
                forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer.renderer,
                queue: nil
            ) { [weak self] _ in
                Task { await self?.decodeFailed() }
            },
            center.addObserver(
                forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
                object: renderer.renderer, queue: nil
            ) { [weak self] _ in
                Task { await self?.flushChanged() }
            },
        ]
    }

    private func decodeFailed() {
        failuresSinceAdmission += 1
        troubles?.yield(.decodeFailed)
    }

    private func flushChanged() {
        if needsFlush {
            troubles?.yield(.needsFlush)
        }
    }
}
