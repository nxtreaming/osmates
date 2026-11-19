import AVFoundation
import CoreVideo
import VideoToolbox

struct StreamSpec {
    let name: String
    let codec: CMVideoCodecType
    let width: Int
    let height: Int
    let bitRate: Int

    static let frameRate = 60
    static let keyFrameInterval = 120

    var fileName: String { "\(name)-\(height)p.mp4" }

    static let all = [
        StreamSpec(name: "h264", codec: kCMVideoCodecType_H264, width: 1920, height: 1080, bitRate: 8_000_000),
        StreamSpec(name: "hevc", codec: kCMVideoCodecType_HEVC, width: 1920, height: 1080, bitRate: 5_000_000),
        StreamSpec(name: "h264", codec: kCMVideoCodecType_H264, width: 3840, height: 2160, bitRate: 35_000_000),
        StreamSpec(name: "hevc", codec: kCMVideoCodecType_HEVC, width: 3840, height: 2160, bitRate: 20_000_000),
    ]
}

// Fine noise and moving blocks make an encoder at a streaming bit rate spend its bits as on detailed footage.
struct Pattern {
    let width: Int
    let height: Int
    private let noise: [UInt8]
    private let blocks: [(x: Int, y: Int, w: Int, h: Int, dx: Int, dy: Int)]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        var state: UInt32 = 0x9E37_79B9
        noise = (0..<(256 * 256)).map { _ in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(state % 25)
        }
        blocks = (0..<12).map { index in
            (
                x: (index * 397) % width, y: (index * 211) % height, w: width / (6 + index % 4),
                h: height / (5 + index % 3), dx: 2 + index % 5 * 3, dy: 1 + index % 3 * 2
            )
        }
    }

    func luma(_ plane: UnsafeMutablePointer<UInt8>, stride: Int, frame t: Int) {
        let rects = blocks.map { block in
            (
                x: (block.x + block.dx * t) % (width + block.w) - block.w,
                y: (block.y + block.dy * t) % (height + block.h) - block.h, w: block.w, h: block.h
            )
        }
        let columns = (0..<width).map { x in (x + 2 * t) * 160 / width % 200 }
        noise.withUnsafeBufferPointer { noise in
            for y in 0..<height {
                let row = plane + y * stride
                let noiseRow = ((y + 3 * t) & 255) << 8
                let rampY = (y + t) * 40 / height % 200
                for x in 0..<width {
                    var ramp = columns[x] + rampY
                    if ramp >= 200 { ramp -= 200 }
                    row[x] = UInt8(16 + ramp / 2 + Int(noise[noiseRow | ((x + 5 * t) & 255)]))
                }
                for rect in rects where y >= rect.y && y < rect.y + rect.h {
                    let from = max(rect.x, 0)
                    let to = min(rect.x + rect.w, width)
                    guard from < to else { continue }
                    let band = ((y - rect.y) >> 3) & 1
                    for x in from..<to {
                        let checker = (((x - rect.x) >> 3) & 1) ^ band
                        row[x] = UInt8(checker == 1 ? 200 : 40) &+ noise[noiseRow | (x & 255)] / 2
                    }
                }
            }
        }
    }

    func chroma(
        cb: UnsafeMutablePointer<UInt8>, cr: UnsafeMutablePointer<UInt8>, step: Int, stride: Int, frame t: Int
    ) {
        for y in 0..<(height / 2) {
            let cbRow = cb + y * stride
            let crRow = cr + y * stride
            let v = UInt8(64 + (y * 2 + t) % 128)
            for x in 0..<(width / 2) {
                cbRow[x * step] = UInt8(64 + (x * 2 + 3 * t) % 128)
                crRow[x * step] = v
            }
        }
    }

    func fill(_ buffer: CVPixelBuffer, frame: Int) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let lumaPlane = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
            let chromaPlane = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)
        else { throw ProbeError.failed("the encoder's pixel buffer is not NV12") }
        let y = lumaPlane.assumingMemoryBound(to: UInt8.self)
        let uv = chromaPlane.assumingMemoryBound(to: UInt8.self)
        luma(y, stride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), frame: frame)
        chroma(cb: uv, cr: uv + 1, step: 2, stride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1), frame: frame)
    }
}

enum ProbeError: Error, CustomStringConvertible {
    case usage(String)
    case failed(String)
    case status(String, OSStatus)

    var description: String {
        switch self {
        case .usage(let text): text
        case .failed(let reason): reason
        case .status(let call, let status): "\(call) failed: \(status)"
        }
    }
}

func check(_ status: OSStatus, _ call: String) throws {
    guard status == noErr else { throw ProbeError.status(call, status) }
}

func makeStream(_ spec: StreamSpec, frames: Int, into folder: URL) async throws -> URL {
    var made: VTCompressionSession?
    let encoder = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
    let source =
        [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: spec.width, kCVPixelBufferHeightKey: spec.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ] as CFDictionary
    try check(
        VTCompressionSessionCreate(
            allocator: nil, width: Int32(spec.width), height: Int32(spec.height), codecType: spec.codec,
            encoderSpecification: encoder, imageBufferAttributes: source, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &made), "VTCompressionSessionCreate")
    guard let session = made else { throw ProbeError.failed("VideoToolbox gave no compression session") }
    defer { VTCompressionSessionInvalidate(session) }
    let profile =
        spec.codec == kCMVideoCodecType_H264
        ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
    let properties: [CFString: Any] = [
        kVTCompressionPropertyKey_RealTime: false,
        kVTCompressionPropertyKey_ProfileLevel: profile,
        kVTCompressionPropertyKey_AverageBitRate: spec.bitRate,
        kVTCompressionPropertyKey_ExpectedFrameRate: StreamSpec.frameRate,
        kVTCompressionPropertyKey_MaxKeyFrameInterval: StreamSpec.keyFrameInterval,
        kVTCompressionPropertyKey_AllowFrameReordering: true,
    ]
    for (key, value) in properties {
        try check(VTSessionSetProperty(session, key: key, value: value as CFTypeRef), "VTSessionSetProperty \(key)")
    }
    try check(VTCompressionSessionPrepareToEncodeFrames(session), "VTCompressionSessionPrepareToEncodeFrames")
    guard let pool = VTCompressionSessionGetPixelBufferPool(session) else {
        throw ProbeError.failed("the encoder has no pixel buffer pool")
    }

    final class Output: @unchecked Sendable {
        let lock = NSLock()
        var samples: [CMSampleBuffer] = []
        var failure: OSStatus = noErr
    }
    let pattern = Pattern(width: spec.width, height: spec.height)
    let output = Output()
    for index in 0..<frames {
        var pooled: CVPixelBuffer?
        try check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pooled), "CVPixelBufferPoolCreatePixelBuffer")
        guard let buffer = pooled else { throw ProbeError.failed("the encoder's pool gave no pixel buffer") }
        try pattern.fill(buffer, frame: index)
        let time = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(StreamSpec.frameRate))
        let duration = CMTime(value: 1, timescale: CMTimeScale(StreamSpec.frameRate))
        try check(
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: buffer, presentationTimeStamp: time, duration: duration, frameProperties: nil,
                infoFlagsOut: nil
            ) { status, _, sample in
                output.lock.withLock {
                    if status != noErr { output.failure = status }
                    if let sample { output.samples.append(sample) }
                }
            }, "VTCompressionSessionEncodeFrame")
    }
    try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid), "CompleteFrames")
    let samples = output.lock.withLock { output.samples }
    try check(output.lock.withLock { output.failure }, "the encoder's output")
    guard let format = samples.first.flatMap(CMSampleBufferGetFormatDescription) else {
        throw ProbeError.failed("the encoder gave no frames")
    }

    let url = folder.appendingPathComponent(spec.fileName)
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
    let receiver = writer.inputReceiver(for: input)
    try writer.start()
    writer.startSession(atSourceTime: .zero)
    for sample in samples {
        try await receiver.append(CMReadySampleBuffer(unsafeBuffer: sample))
    }
    receiver.finish()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        writer.finishWriting { continuation.resume() }
    }
    guard writer.status == .completed else {
        throw ProbeError.failed(
            "writing \(url.lastPathComponent) failed: \(writer.error?.localizedDescription ?? "no error given")")
    }
    return url
}

func writeY4M(width: Int, height: Int, frames: Int) {
    let pattern = Pattern(width: width, height: height)
    let lumaSize = width * height
    let chromaSize = lumaSize / 4
    let frame = UnsafeMutablePointer<UInt8>.allocate(capacity: lumaSize + 2 * chromaSize)
    defer { frame.deallocate() }
    let header = "YUV4MPEG2 W\(width) H\(height) F\(StreamSpec.frameRate):1 Ip A1:1 C420jpeg\n"
    fputs(header, stdout)
    for index in 0..<frames {
        pattern.luma(frame, stride: width, frame: index)
        pattern.chroma(
            cb: frame + lumaSize, cr: frame + lumaSize + chromaSize, step: 1, stride: width / 2, frame: index)
        fputs("FRAME\n", stdout)
        fwrite(frame, 1, lumaSize + 2 * chromaSize, stdout)
    }
    fflush(stdout)
}
