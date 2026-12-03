import AVFoundation
import CoreMedia
import Foundation
import OSMatesApplication
import OSMatesDomain

// A view's decoder on the viewing Mac, which its window ends: the display layer's renderer on a render synchronizer
// running at rate 1 on the host clock. Each frame becomes a sample buffer of its `stream`'s avcC, stamped with the
// synchronizer's time when handed over, so it shows once decoded (ADR-0174 point 11).
public protocol ShownFrames: FrameDecoding {
    func end() async
}

public enum RendererFrames {
    // The synchronizer's receiver from macOS 27 on, the renderer's own queue before it (ADR-0221). The renderer is the
    // layer's, so it is read on the main actor.
    @MainActor
    public static func showing(
        in layer: AVSampleBufferDisplayLayer,
        macOS: HostMacOS = HostMacOS(ProcessInfo.processInfo.operatingSystemVersion)
    ) -> any ShownFrames {
        if macOS.has(.sampleBufferReceiver), #available(macOS 27.0, *) {
            return ReceiverFrames.showing(in: layer)
        }
        return EnqueuedFrames.showing(in: layer)
    }
}

// The renderer as the synchronizer's receiver, which tells each hand-over's outcome.
@available(macOS 27.0, *)
actor ReceiverFrames: ShownFrames {
    private var troubles: AsyncStream<DecoderTrouble>.Continuation?
    private let synchronizer: AVSampleBufferRenderSynchronizer
    private let receiver: AVSampleBufferVideoRenderer.Receiver
    private var listening: Task<Void, Never>?

    init(receiver: sending AVSampleBufferVideoRenderer.Receiver, synchronizer: AVSampleBufferRenderSynchronizer) {
        self.receiver = receiver
        self.synchronizer = synchronizer
    }

    @MainActor
    static func showing(in layer: AVSampleBufferDisplayLayer) -> ReceiverFrames {
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let receiver = synchronizer.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
        synchronizer.rate = 1
        return ReceiverFrames(receiver: receiver, synchronizer: synchronizer)
    }

    func admit(_ frame: ViewFrame, format: ViewStreamFormat) async -> FrameAdmission {
        listen()
        guard let sample = ViewSamples.sample(of: frame, format: format, at: synchronizer.currentTime()) else {
            return .needsFlush
        }
        do {
            switch try await receiver.enqueue(CMReadySampleBuffer(unsafeBuffer: sample)) {
            case .enqueued: return .admitted
            case .enqueuedWithDecodeFailures: return .admittedWithDecodeFailures
            case .cancelledDueToFlush: return .flushed
            case .cancelledDueToFlushRequiredToResume, .cancelledDueToError: return .needsFlush
            @unknown default: return .needsFlush
            }
        } catch {
            return .flushed
        }
    }

    func flush() async {
        receiver.flush()
    }

    func trouble() -> AsyncStream<DecoderTrouble> {
        let (stream, continuation) = AsyncStream.makeStream(of: DecoderTrouble.self)
        troubles?.finish()
        troubles = continuation
        return stream
    }

    // The window closed: the synchronizer stops.
    func end() {
        listening?.cancel()
        troubles?.finish()
        troubles = nil
        synchronizer.rate = 0
    }

    private func listen() {
        guard listening == nil else { return }
        let events = receiver.renderingEventsAfterFinishedEnqueuing
        listening = Task { [weak self] in
            for await event in events {
                let trouble: DecoderTrouble =
                    switch event {
                    case .didFailToDecode: .decodeFailed
                    case .requiresFlushToResumeDecoding, .failed: .needsFlush
                    @unknown default: .needsFlush
                    }
                await self?.report(trouble)
            }
        }
    }

    private func report(_ trouble: DecoderTrouble) {
        troubles?.yield(trouble)
    }
}
