import AVFoundation
import Darwin
import VideoToolbox

struct Clip {
    let name: String
    let format: CMVideoFormatDescription
    let samples: [CMReadySampleBuffer<CMSampleBuffer.DynamicContent>]
    let frameRate: Double

    var codec: String { fourCC(CMFormatDescriptionGetMediaSubType(format)) }
    var size: CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(format) }
    var bytes: Int {
        samples.reduce(0) { total, sample in
            total + sample.withUnsafeSampleBuffer { CMSampleBufferGetTotalSampleSize($0) }
        }
    }
}

func fourCC(_ code: FourCharCode) -> String {
    String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, encoding: .ascii) ?? "\(code)"
}

func loadClip(_ url: URL) async throws -> Clip {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw ProbeError.failed("\(url.lastPathComponent) has no video track")
    }
    let frameRate = Double(try await track.load(.nominalFrameRate))
    let reader = try AVAssetReader(asset: asset)
    let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
    try reader.start()
    var samples: [CMReadySampleBuffer<CMSampleBuffer.DynamicContent>] = []
    while let sample = try await provider.next() {
        // A reader's markers hold no sample.
        if sample.sampleCount > 0 { samples.append(sample) }
    }
    guard let format = samples.first?.withUnsafeSampleBuffer({ CMSampleBufferGetFormatDescription($0) }) else {
        throw ProbeError.failed("\(url.lastPathComponent) has no frames")
    }
    return Clip(
        name: url.lastPathComponent, format: format, samples: samples, frameRate: frameRate > 0 ? frameRate : 60)
}

// VideoToolbox runs the decoder in VTDecoderXPCService: the ones started after this process are this probe's.
struct CPUTime {
    var process: Double
    var services: Double

    static func now() -> CPUTime {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return CPUTime(process: seconds(usage.ru_utime) + seconds(usage.ru_stime), services: serviceSeconds())
    }

    static let serviceNames: Set = ["VTDecoderXPCService", "VTEncoderXPCService"]
    static let othersServices = Set(services())

    static func services() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let found = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return pids.prefix(Int(max(found, 0))).filter { pid in
            var name = [CChar](repeating: 0, count: 256)
            return pid > 0 && proc_name(pid, &name, UInt32(name.count)) > 0
                && serviceNames.contains(String(cString: name))
        }
    }

    static func serviceSeconds() -> Double {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        var total: UInt64 = 0
        for pid in services() where !othersServices.contains(pid) {
            var info = rusage_info_v2()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            if status == 0 { total += info.ri_user_time + info.ri_system_time }
        }
        return Double(total) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    static func - (lhs: CPUTime, rhs: CPUTime) -> CPUTime {
        CPUTime(process: lhs.process - rhs.process, services: lhs.services - rhs.services)
    }
}

struct DecodeOptions {
    var hardware = true
    var copiesOut = false
    var paced = false
}

struct DecodeRun {
    var frames = 0
    var errors = 0
    var wall = 0.0
    var cpu = CPUTime(process: 0, services: 0)
    var usedHardware = false
    var pixelFormat = ""
}

func decode(_ clip: Clip, options: DecodeOptions) throws -> DecodeRun {
    let specification: [CFString: Any] =
        options.hardware
        ? [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
        : [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false]
    let destination: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    var made: VTDecompressionSession?
    try check(
        VTDecompressionSessionCreate(
            allocator: nil, formatDescription: clip.format, decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: destination as CFDictionary, outputCallback: nil, decompressionSessionOut: &made),
        "VTDecompressionSessionCreate")
    guard let session = made else { throw ProbeError.failed("VideoToolbox gave no decompression session") }
    defer { VTDecompressionSessionInvalidate(session) }
    var run = DecodeRun()
    var hardware: CFBoolean?
    _ = withUnsafeMutablePointer(to: &hardware) {
        VTSessionCopyProperty(
            session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil,
            valueOut: $0)
    }
    run.usedHardware = hardware.map(CFBooleanGetValue) ?? false

    let size = clip.size
    let copy = UnsafeMutableRawPointer.allocate(byteCount: Int(size.width) * Int(size.height) * 2, alignment: 64)
    defer { copy.deallocate() }
    let lock = NSLock()
    var frames = 0
    var errors = 0
    var format: OSType = 0
    let copiesOut = options.copiesOut
    let interval = 1 / clip.frameRate

    let output: VTDecompressionOutputHandler = { status, _, image, _, _ in
        guard status == noErr, let image else {
            lock.withLock { errors += 1 }
            return
        }
        if copiesOut {
            CVPixelBufferLockBaseAddress(image, .readOnly)
            var offset = 0
            for plane in 0..<CVPixelBufferGetPlaneCount(image) {
                let rows = CVPixelBufferGetHeightOfPlane(image, plane)
                let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                let length = CVPixelBufferGetWidthOfPlane(image, plane) * (plane == 0 ? 1 : 2)
                guard let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) else { continue }
                for row in 0..<rows {
                    memcpy(copy + offset, base + row * stride, length)
                    offset += length
                }
            }
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
        }
        lock.withLock {
            frames += 1
            format = CVPixelBufferGetPixelFormatType(image)
        }
    }

    let before = CPUTime.now()
    let start = Date()
    for (index, sample) in clip.samples.enumerated() {
        if options.paced {
            let due = start.addingTimeInterval(Double(index) * interval).timeIntervalSinceNow
            if due > 0 { usleep(useconds_t(due * 1_000_000)) }
        }
        let status = sample.withUnsafeSampleBuffer { buffer in
            VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: buffer, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil,
                outputHandler: output)
        }
        if status != noErr { lock.withLock { errors += 1 } }
    }
    try check(
        VTDecompressionSessionWaitForAsynchronousFrames(session), "VTDecompressionSessionWaitForAsynchronousFrames")
    run.wall = Date().timeIntervalSince(start)
    run.cpu = CPUTime.now() - before
    lock.withLock {
        run.frames = frames
        run.errors = errors
        run.pixelFormat = fourCC(format)
    }
    return run
}
