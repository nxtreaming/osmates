import AVFoundation
import CoreMedia
import Foundation
import OSMatesApplication
import OSMatesDomain

// A view's decoder on the viewing Mac: the display layer's renderer as a render synchronizer's receiver, running at
// rate 1 on the host clock. Each frame becomes a sample buffer of its `stream`'s avcC, stamped with the synchronizer's
// time when handed over, so it shows once decoded (ADR-0174 point 11).
public actor RendererFrames: FrameDecoding {
    private var troubles: AsyncStream<DecoderTrouble>.Continuation?
    private let synchronizer: AVSampleBufferRenderSynchronizer
    private let receiver: AVSampleBufferVideoRenderer.Receiver
    private var listening: Task<Void, Never>?

    init(receiver: sending AVSampleBufferVideoRenderer.Receiver, synchronizer: AVSampleBufferRenderSynchronizer) {
        self.receiver = receiver
        self.synchronizer = synchronizer
    }

    // The layer shows what the receiver decodes; the renderer is the layer's, so it is read on the main actor.
    @MainActor
    public static func showing(in layer: AVSampleBufferDisplayLayer) -> RendererFrames {
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let receiver = synchronizer.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
        synchronizer.rate = 1
        return RendererFrames(receiver: receiver, synchronizer: synchronizer)
    }

    public func admit(_ frame: ViewFrame, format: ViewStreamFormat) async -> FrameAdmission {
        listen()
        guard let sample = Self.sample(of: frame, format: format, at: synchronizer.currentTime()) else {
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

    public func flush() async {
        receiver.flush()
    }

    public func trouble() -> AsyncStream<DecoderTrouble> {
        let (stream, continuation) = AsyncStream.makeStream(of: DecoderTrouble.self)
        troubles?.finish()
        troubles = continuation
        return stream
    }

    // The window closed: the synchronizer stops.
    public func end() {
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

    // Nil for parameter sets or data the system won't take, which the receiver's caller flushes for. Each is made here
    // whole, so it goes to the receiver as its own.
    private nonisolated static func sample(of frame: ViewFrame, format: ViewStreamFormat, at time: CMTime)
        -> sending CMSampleBuffer?
    {
        guard let description = description(of: format) else { return nil }
        var block: CMBlockBuffer?
        let length = frame.data.count
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: length,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
            let block
        else { return nil }
        let copied = frame.data.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var size = length
        var sample: CMSampleBuffer?
        guard
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: description, sampleCount: 1,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            let sample
        else { return nil }
        if !frame.isKeyFrame,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
            CFArrayGetCount(attachments) > 0
        {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                first, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private nonisolated static func description(of format: ViewStreamFormat) -> CMVideoFormatDescription? {
        let extensions =
            [
                kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["avcC": format.parameterSets]
            ] as CFDictionary
        var description: CMVideoFormatDescription?
        guard
            CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_H264, width: Int32(format.size.width),
                height: Int32(format.size.height), extensions: extensions, formatDescriptionOut: &description)
                == noErr,
            let description
        else { return nil }
        return description
    }
}
