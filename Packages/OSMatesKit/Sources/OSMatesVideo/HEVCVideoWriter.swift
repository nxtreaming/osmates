import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import OSMatesDomain
import Synchronization
import VideoToolbox

public enum VideoError: Error, Equatable, Sendable, CustomStringConvertible {
    case noHardwareEncoder
    case refused(String)

    public var description: String {
        switch self {
        case .noHardwareEncoder:
            "This Mac has no hardware HEVC encoder, which a recording's video needs."
        case .refused(let reason):
            "The video could not start: \(reason)"
        }
    }
}

// HEVC (`hvc1`) in an MP4 of fragments, 10 seconds by default, so that a worker that dies leaves a file that plays up
// to its last fragment; on the Mac's hardware encoder only, in real time, without reordering, at the size it was made
// with, later frames scaled to fit (ADR-0101 point 13).
public final class HEVCVideoWriter: @unchecked Sendable {
    // Average bits a second at 1920 x 1080, scaled by pixels.
    static let bitRateAt1080p = 1_000_000.0

    private struct State {
        var first: Duration?
        var last: Duration?
        var frames = 0
        var dropped = 0
        // How it ended by itself, before a finish.
        var end: VideoEnd?
        var problem: String?
        var finished = false
    }

    public let url: URL
    public let width: Int
    public let height: Int
    // The longest a fragment lasts, and between two key frames.
    public let fragment: Duration
    private let maxBytes: UInt64
    private let frameDuration: Duration
    // Room kept for the fragments the encoder still holds.
    private let reserve: UInt64
    // Used under `state`'s lock, or by the one finish once nothing appends.
    private let writer: AVAssetWriter
    private let receiver: AVAssetWriterInput.PixelBufferReceiver
    private let state = Mutex(State())

    // Sizes become even, as 4:2:0 needs.
    public init(
        url: URL, width: Int, height: Int, maxBytes: UInt64, framesPerSecond: Int = 5,
        fragment: Duration = .seconds(10), hasHardwareEncoder: () -> Bool = HEVCVideoWriter.hasHardwareEncoder
    ) throws {
        guard hasHardwareEncoder() else { throw VideoError.noHardwareEncoder }
        self.url = url
        self.width = max(2, width & ~1)
        self.height = max(2, height & ~1)
        self.fragment = fragment
        self.maxBytes = maxBytes
        frameDuration = .seconds(1) / max(framesPerSecond, 1)
        let bitRate = Self.bitRate(width: self.width, height: self.height)
        reserve = Self.reserve(bitRate: bitRate, fragment: fragment)
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            throw VideoError.refused(String(describing: error))
        }
        writer.movieFragmentInterval = CMTime(seconds: fragment / .seconds(1), preferredTimescale: 600)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: self.width,
            AVVideoHeightKey: self.height,
            AVVideoEncoderSpecificationKey: [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
            ],
            // The buffers hold sRGB pixels, untagged, so the file is tagged with what they hold.
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                kVTCompressionPropertyKey_RealTime as String: true,
                AVVideoExpectedSourceFrameRateKey: framesPerSecond,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalDurationKey: fragment / .seconds(1),
                AVVideoAverageBitRateKey: bitRate,
            ],
        ]
        // An input refuses settings by raising, which no Swift code catches.
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw VideoError.refused("the writer does not take HEVC at \(self.width) x \(self.height)")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        guard writer.canAdd(input) else { throw VideoError.refused("the writer takes no video input") }
        receiver = writer.inputPixelBufferReceiver(
            for: input,
            pixelBufferAttributes: CVPixelBufferCreationAttributes(
                pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
                size: CVImageSize(width: self.width, height: self.height)))
        do {
            try writer.start()
        } catch {
            throw VideoError.refused(String(describing: error))
        }
        // The recording's folder is the owner's only; its files are too.
        chmod(url.path(percentEncoded: false), 0o600)
    }

    static func bitRate(width: Int, height: Int) -> Int {
        max(1, Int((bitRateAt1080p * Double(width * height) / (1920 * 1080)).rounded()))
    }

    static func reserve(bitRate: Int, fragment: Duration) -> UInt64 {
        UInt64(Double(bitRate) / 8 * (fragment / .seconds(1)) * 2)
    }

    public static func hasHardwareEncoder() -> Bool {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let encoders = list as? [[String: Any]] else {
            return false
        }
        return encoders.contains { encoder in
            (encoder[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == kCMVideoCodecType_HEVC
                && (encoder[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool) == true
        }
    }

    // False once it ended by itself: at its budget, or when the encoder failed.
    public var isWriting: Bool {
        state.withLock { !$0.finished && $0.end == nil }
    }

    public var end: VideoEnd? {
        state.withLock { $0.end }
    }

    // The first frame's time, which the movie starts at; nil before one.
    public var firstFrame: Duration? {
        state.withLock { $0.first }
    }

    // `time` is since the video began, and later than the last frame's. In real time, a frame the encoder is not ready
    // for is dropped.
    @discardableResult
    public func append(_ image: CGImage, at time: Duration) -> Bool {
        state.withLock { state in
            guard !state.finished, state.end == nil, state.last.map({ time > $0 }) ?? true else { return false }
            if bytes + reserve >= maxBytes {
                state.end = .capped
                return false
            }
            guard let buffer = pixelBuffer(of: image) else {
                state.dropped += 1
                return false
            }
            if state.first == nil {
                writer.startSession(atSourceTime: Self.time(time))
                state.first = time
            }
            do {
                guard try receiver.appendImmediately(buffer, with: Self.time(time)) else {
                    state.dropped += 1
                    return false
                }
            } catch {
                state.end = .failed
                state.problem = String(describing: error)
                return false
            }
            state.frames += 1
            state.last = time
            return true
        }
    }

    // The movie lasts until `until` when that is after the last frame, which stays on screen till then, and at least
    // a frame's time past it: a session ends before a frame at its end. A video without a frame leaves no file.
    public func finish(_ end: VideoEnd, until: Duration?) async -> VideoSummary {
        let taken = state.withLock { state -> State? in
            guard !state.finished else { return nil }
            state.finished = true
            return state
        }
        guard let taken else {
            return summary(of: state.withLock { $0 }, end: end)
        }
        guard let first = taken.first, let last = taken.last else {
            writer.cancelWriting()
            return summary(of: taken, end: taken.end ?? end, bytes: 0)
        }
        let ending = max(last + frameDuration, until ?? last)
        writer.endSession(atSourceTime: Self.time(ending))
        receiver.finish()
        let writer = writer
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        var ended = taken
        if writer.status != .completed {
            ended.end = .failed
            ended.problem = writer.error.map { String(describing: $0) } ?? "the writer did not finish"
        }
        var summary = summary(of: ended, end: ended.end ?? end)
        summary.duration = (ending - first) / .seconds(1)
        return summary
    }

    private func summary(of state: State, end: VideoEnd, bytes: UInt64? = nil) -> VideoSummary {
        let duration = state.first.flatMap { first in state.last.map { ($0 - first) / .seconds(1) } } ?? 0
        return VideoSummary(
            bytes: bytes ?? self.bytes, frames: state.frames, dropped: state.dropped, duration: duration, width: width,
            height: height, end: end, problem: state.problem)
    }

    public var bytes: UInt64 {
        var status = stat()
        guard stat(url.path(percentEncoded: false), &status) == 0 else { return 0 }
        return UInt64(status.st_size)
    }

    static func time(_ duration: Duration) -> CMTime {
        CMTime(value: Int64((duration / .microseconds(1)).rounded()), timescale: 1_000_000)
    }

    // Black around an image of another shape.
    private func pixelBuffer(of image: CGImage) -> CVReadOnlyPixelBuffer? {
        guard let pool = receiver.pixelBufferPool else { return nil }
        var buffer: CVMutablePixelBuffer
        do {
            buffer = try pool.makeMutablePixelBuffer()
        } catch {
            return nil
        }
        let (width, height) = (width, height)
        let drawn = buffer.accessUnsafeMutableRawPlaneBytes { planes -> Bool in
            guard let plane = planes.first,
                let context = CGContext(
                    data: plane.bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: plane.properties.bytesPerRow,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            let whole = CGRect(x: 0, y: 0, width: width, height: height)
            let place = Self.fitted(width: image.width, height: image.height, into: whole)
            if place != whole {
                context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
                context.fill(whole)
            }
            context.interpolationQuality = place.size == whole.size ? .none : .high
            context.draw(image, in: place)
            return true
        }
        return drawn ? CVReadOnlyPixelBuffer(buffer) : nil
    }

    static func fitted(width: Int, height: Int, into frame: CGRect) -> CGRect {
        guard width > 0, height > 0 else { return frame }
        let scale = min(frame.width / CGFloat(width), frame.height / CGFloat(height))
        let size = CGSize(width: (CGFloat(width) * scale).rounded(), height: (CGFloat(height) * scale).rounded())
        return CGRect(
            x: ((frame.width - size.width) / 2).rounded(), y: ((frame.height - size.height) / 2).rounded(),
            width: size.width, height: size.height)
    }
}
