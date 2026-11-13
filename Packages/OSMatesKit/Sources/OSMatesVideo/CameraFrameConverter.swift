import CoreMedia
import CoreVideo
import Foundation
import OSMatesDomain
import VideoToolbox

// A camera's frames in the format and size of a guest's stream (ADR-0198): VTPixelTransferSession scales each into the
// stream's size, letterboxed, with BT.601's matrix, which the camera's color matching descriptor names; YUY2 comes out
// of the transfer as `yuvs`, whose bytes run Y0 Cb Y1 Cr as YUY2's do, and MJPEG from the JPEG encoder.
//
// @unchecked: the sessions and the pool are VideoToolbox's, and `lock` keeps one conversion at a time.
public final class CameraFrameConverter: @unchecked Sendable {
    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case noConverter(OSStatus)
        case noEncoder(OSStatus)

        public var description: String {
            switch self {
            case .noConverter(let status): "the camera's frames cannot be converted (\(status))"
            case .noEncoder(let status): "the JPEG encoder isn't available (\(status))"
            }
        }
    }

    // JPEG's quality, 0 to 1: a frame stays well under the 2 bytes a pixel the device offers the guest.
    public static let quality = 0.8

    public let stream: CameraStream
    private let transfer: VTPixelTransferSession
    private let pool: CVPixelBufferPool
    private let encoder: VTCompressionSession?
    private let lock = NSLock()
    private var frames: Int64 = 0
    private var isInvalidated = false

    public init(stream: CameraStream) throws(Failure) {
        self.stream = stream
        var transferSession: VTPixelTransferSession?
        let made = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferSession)
        guard made == noErr, let transferSession else { throw .noConverter(made) }
        let properties: [CFString: CFTypeRef] = [
            kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_Letterbox,
            kVTPixelTransferPropertyKey_DestinationYCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4,
            kVTPixelTransferPropertyKey_DestinationColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTPixelTransferPropertyKey_DestinationTransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
        ]
        for (key, value) in properties {
            VTSessionSetProperty(transferSession, key: key, value: value)
        }
        switch stream.format {
        case .yuy2:
            guard let made = Self.makePool(format: kCVPixelFormatType_422YpCbCr8_yuvs, stream: stream) else {
                VTPixelTransferSessionInvalidate(transferSession)
                throw .noConverter(kCVReturnAllocationFailed)
            }
            pool = made
            encoder = nil
        case .mjpeg:
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: stream.width,
                kCVPixelBufferHeightKey: stream.height,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            ]
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(stream.width), height: Int32(stream.height),
                codecType: kCMVideoCodecType_JPEG, encoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary, compressedDataAllocator: nil, outputCallback: nil,
                refcon: nil, compressionSessionOut: &session)
            guard status == noErr, let session else {
                VTPixelTransferSessionInvalidate(transferSession)
                throw .noEncoder(status)
            }
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: Self.quality as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTCompressionSessionPrepareToEncodeFrames(session)
            guard let sessionPool = VTCompressionSessionGetPixelBufferPool(session) else {
                VTCompressionSessionInvalidate(session)
                VTPixelTransferSessionInvalidate(transferSession)
                throw .noEncoder(kVTInvalidSessionErr)
            }
            pool = sessionPool
            encoder = session
        }
        transfer = transferSession
    }

    deinit {
        invalidate()
    }

    private static func makePool(format: OSType, stream: CameraStream) -> CVPixelBufferPool? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferWidthKey: stream.width,
            kCVPixelBufferHeightKey: stream.height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        return status == kCVReturnSuccess ? pool : nil
    }

    // The frame as the guest takes it: YUY2's pixels row after row, or one JPEG; nil when it could not be converted.
    public func convert(_ image: CVPixelBuffer) -> Data? {
        lock.withLock {
            guard !isInvalidated else { return nil }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer,
                VTPixelTransferSessionTransferImage(transfer, from: image, to: buffer) == noErr
            else { return nil }
            if let encoder {
                return encode(buffer, with: encoder)
            }
            return Self.packed(buffer, rowBytes: stream.width * 2, rows: stream.height)
        }
    }

    // A black frame of the stream's, made without a camera.
    public func blank() -> Data? {
        guard let black = Self.black(width: stream.width, height: stream.height) else { return nil }
        return convert(black)
    }

    // Y 16 and Cb, Cr 128: black in BT.601's limited range.
    static func black(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()] as CFDictionary
        guard
            CVPixelBufferCreate(
                nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &buffer)
                == kCVReturnSuccess, let buffer
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for (plane, value) in [(0, UInt8(16)), (1, UInt8(128))] {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
            memset(
                base, Int32(value),
                CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                    * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        return buffer
    }

    // The rows without the padding CoreVideo leaves at their ends.
    private static func packed(_ buffer: CVPixelBuffer, rowBytes: Int, rows: Int) -> Data? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard rowBytes > 0, rows > 0, stride >= rowBytes, CVPixelBufferGetHeight(buffer) >= rows else { return nil }
        var data = Data(count: rowBytes * rows)
        let copied = data.withUnsafeMutableBytes { target -> Bool in
            guard let start = target.baseAddress else { return false }
            for row in 0..<rows {
                memcpy(start + row * rowBytes, base + row * stride, rowBytes)
            }
            return true
        }
        return copied ? data : nil
    }

    // One JPEG, waited for: the encoder hands it over before CompleteFrames returns.
    private func encode(_ buffer: CVPixelBuffer, with session: VTCompressionSession) -> Data? {
        let box = JPEGBox()
        let time = CMTime(value: frames, timescale: 30)
        frames += 1
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: time, duration: .invalid, frameProperties: nil,
            infoFlagsOut: nil
        ) { status, flags, sample in
            guard status == noErr, !flags.contains(.frameDropped), let sample else { return }
            box.set(Self.bytes(of: sample))
        }
        guard status == noErr else { return nil }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return box.data
    }

    private static func bytes(of sample: CMSampleBuffer) -> Data? {
        guard let data = try? sample.dataBuffer?.dataBytes(), !data.isEmpty else { return nil }
        return data
    }

    public func invalidate() {
        let first = lock.withLock { () -> Bool in
            defer { isInvalidated = true }
            return !isInvalidated
        }
        guard first else { return }
        if let encoder {
            VTCompressionSessionInvalidate(encoder)
        }
        VTPixelTransferSessionInvalidate(transfer)
    }
}

// The encoder's output, which its handler sets on VideoToolbox's thread.
private final class JPEGBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?

    func set(_ data: Data?) {
        lock.withLock { stored = data }
    }

    var data: Data? {
        lock.withLock { stored }
    }
}

// A picture a test can tell apart after any conversion: white on the left half, black on the right, in BT.601's
// limited range.
public enum CameraTestPattern {
    public static func halves(width: Int, height: Int) -> CVPixelBuffer? {
        guard let buffer = CameraFrameConverter.black(width: width, height: height) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<height {
            memset(luma + row * stride, 235, width / 2)
        }
        return buffer
    }
}
