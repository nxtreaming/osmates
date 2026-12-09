import CoreMedia
import CoreVideo
import Foundation
import OSMatesDomain
import Synchronization
import VideoToolbox

// One view's H.264 session: low-latency rate control on the hardware encoder, real time, no reordering, a key frame
// only when asked. A canvas goes through VTPixelTransferSession into a buffer of the session's own pool, scaled to the
// encoded size; the pool never holds more than 4 buffers. Presentation times advance one interval per frame, so a
// frame is a frame's share of the target however long it waited (ADR-0174).
//
// @unchecked: the sessions and the pool are VideoToolbox's, encode runs on one queue at a time, the frame count and
// the end are under `state`, and the output handler only hands its result on.
public final class LowLatencyEncoder: @unchecked Sendable {
    // 2 frames in flight, 1 being filled, 1 the encoder may still hold.
    public static let poolThreshold = 4

    public struct Output: Sendable {
        public let reservation: UInt64
        public let generation: UInt64
        public let isKeyFrame: Bool
        // Length-prefixed NAL units.
        public let data: Data
        // The session's AVCDecoderConfigurationRecord, with a key frame.
        public let parameterSets: Data?
    }

    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case noEncoder(OSStatus)
        case refused(OSStatus)
        // The pool's 4 buffers are all in use: the frame is skipped before it is encoded.
        case poolFull
        case dropped
        case invalidated

        public var description: String {
            switch self {
            case .noEncoder(let status): "the hardware H.264 encoder isn't available (\(status))"
            case .refused(let status): "the encoder refused the frame (\(status))"
            case .poolFull: "every buffer of the encoder's pool is in use"
            case .dropped: "the encoder dropped the frame"
            case .invalidated: "the encoder's session ended"
            }
        }
    }

    // A reservation's result, success or not, so its entry goes either way.
    public struct Encoded: Sendable {
        public let reservation: UInt64
        public let result: Result<Output, Failure>
    }

    public typealias Handler = @Sendable (Encoded) -> Void

    // With low-latency rate control VideoToolbox makes a reaction observer, whose first one in a process lists the
    // Mac's cameras through CoreMediaIO; a hosted runner may never answer, and every later session waits behind it. A
    // view's encoder takes it, and the tests of the encoder's own work take VideoToolbox's default.
    enum RateControl {
        case lowLatency, standard

        var specification: [CFString: Any] {
            var specification: [CFString: Any] = [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
            ]
            if self == .lowLatency {
                specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
            }
            return specification
        }
    }

    private final class Context: @unchecked Sendable {
        // Set once at creation and read by VideoToolbox's callback thread.
        let generation: UInt64
        let handler: Handler

        init(generation: UInt64, handler: @escaping Handler) {
            self.generation = generation
            self.handler = handler
        }
    }

    public let width: Int
    public let height: Int
    public let interval: Duration
    private let session: VTCompressionSession
    private let transfer: VTPixelTransferSession
    private let pool: CVPixelBufferPool
    private let context: Context
    private let state = Mutex((frames: Int64(0), isInvalidated: false))

    public convenience init(
        width: Int, height: Int, bitRate: Double, interval: Duration, generation: UInt64,
        handler: @escaping Handler
    ) throws(Failure) {
        try self.init(
            width: width, height: height, bitRate: bitRate, interval: interval, generation: generation,
            rateControl: .lowLatency, handler: handler)
    }

    init(
        width: Int, height: Int, bitRate: Double, interval: Duration, generation: UInt64, rateControl: RateControl,
        handler: @escaping Handler
    ) throws(Failure) {
        self.width = max(2, width & ~1)
        self.height = max(2, height & ~1)
        self.interval = interval
        context = Context(generation: generation, handler: handler)
        let specification = rateControl.specification
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: self.width,
            kCVPixelBufferHeightKey: self.height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(self.width), height: Int32(self.height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification as CFDictionary, imageBufferAttributes: attributes as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let made else { throw .noEncoder(status) }
        session = made
        let framesPerSecond = Double(1) / (interval / .seconds(1))
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: Int(bitRate),
            kVTCompressionPropertyKey_ExpectedFrameRate: framesPerSecond,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int32.max,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (key, value) in properties {
            VTSessionSetProperty(made, key: key, value: value as CFTypeRef)
        }
        VTCompressionSessionPrepareToEncodeFrames(made)
        guard let sessionPool = VTCompressionSessionGetPixelBufferPool(made) else {
            VTCompressionSessionInvalidate(made)
            throw .noEncoder(kVTInvalidSessionErr)
        }
        pool = sessionPool
        var transferSession: VTPixelTransferSession?
        let transferStatus = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferSession)
        guard transferStatus == noErr, let transferSession else {
            VTCompressionSessionInvalidate(made)
            throw .noEncoder(transferStatus)
        }
        VTSessionSetProperty(
            transferSession, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        transfer = transferSession
    }

    deinit {
        invalidate()
    }

    // The canvas, scaled into the session's size; its result comes to the handler on VideoToolbox's thread.
    public func encode(_ canvas: CVPixelBuffer, reservation: UInt64, keyFrame: Bool) throws(Failure) {
        let frame = try state.withLock { state throws(Failure) -> Int64 in
            guard !state.isInvalidated else { throw .invalidated }
            defer { state.frames += 1 }
            return state.frames
        }
        var buffer: CVPixelBuffer?
        let threshold = [kCVPixelBufferPoolAllocationThresholdKey: Self.poolThreshold] as CFDictionary
        let made = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, threshold, &buffer)
        guard made == kCVReturnSuccess, let buffer else {
            throw made == kCVReturnWouldExceedAllocationThreshold ? .poolFull : .refused(made)
        }
        let copied = VTPixelTransferSessionTransferImage(transfer, from: canvas, to: buffer)
        guard copied == noErr else { throw .refused(copied) }
        let timescale: CMTimeScale = 1000
        let step = CMTimeValue(interval / .milliseconds(1))
        let time = CMTime(value: frame * max(step, 1), timescale: timescale)
        let duration = CMTime(value: max(step, 1), timescale: timescale)
        let options = keyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let context = context
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: time, duration: duration,
            frameProperties: options, infoFlagsOut: nil
        ) { status, flags, sample in
            context.handler(
                Encoded(
                    reservation: reservation,
                    result: Self.output(status, flags, sample, reservation: reservation, context: context)))
        }
        guard status == noErr else { throw .refused(status) }
    }

    // A soft long-term target, which the running session takes from its next frames.
    public func setBitRate(_ bitRate: Double) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: Int(bitRate) as CFNumber)
    }

    // Retracts nothing already written; later output is never sent.
    public func invalidate() {
        let first = state.withLock { state -> Bool in
            defer { state.isInvalidated = true }
            return !state.isInvalidated
        }
        guard first else { return }
        VTCompressionSessionInvalidate(session)
        VTPixelTransferSessionInvalidate(transfer)
    }

    private static func output(
        _ status: OSStatus, _ flags: VTEncodeInfoFlags, _ sample: CMSampleBuffer?, reservation: UInt64,
        context: Context
    ) -> Result<Output, Failure> {
        guard status == noErr else { return .failure(.refused(status)) }
        guard !flags.contains(.frameDropped), let sample, let block = CMSampleBufferGetDataBuffer(sample) else {
            return .failure(.dropped)
        }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        let read = CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
        guard read == kCMBlockBufferNoErr, let pointer else { return .failure(.dropped) }
        let data = Data(bytes: pointer, count: length)
        let isKeyFrame = !Self.isNotSync(sample)
        return .success(
            Output(
                reservation: reservation, generation: context.generation, isKeyFrame: isKeyFrame, data: data,
                parameterSets: isKeyFrame ? parameterSets(of: sample) : nil))
    }

    static func isNotSync(_ sample: CMSampleBuffer) -> Bool {
        let array = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        guard let attachments = array as? [[CFString: Any]], let first = attachments.first else { return false }
        return first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
    }

    // The avcC atom the format description carries.
    static func parameterSets(of sample: CMSampleBuffer) -> Data? {
        guard let format = CMSampleBufferGetFormatDescription(sample),
            let atoms = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
            let avcC = atoms["avcC"] as? Data
        else { return nil }
        return avcC
    }
}
