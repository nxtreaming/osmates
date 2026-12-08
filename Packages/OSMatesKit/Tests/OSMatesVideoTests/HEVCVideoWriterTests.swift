import AVFoundation
import CoreGraphics
import CoreMedia
import Darwin
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesVideo

// GitHub's hosted runners are virtual Macs, whose VideoToolbox has no hardware encoder.
let runsInVirtualMac: Bool = {
    var present: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0 && present != 0
}()

let hasHardwareEncoder = HEVCVideoWriter.hasHardwareEncoder()

// What the writer decides before it writes: the hardware encoder, its sizes and its bit rate (ADR-0101 point 13).
@Suite struct HEVCVideoWriterRulesTests {
    @Test func refusesWithoutTheHardwareEncoder() {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-video-\(UUID().uuidString).mp4")
        #expect(throws: VideoError.noHardwareEncoder) {
            try HEVCVideoWriter(url: url, width: 320, height: 200, maxBytes: 1 << 30, hasHardwareEncoder: { false })
        }
        #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test(.enabled(if: !runsInVirtualMac, "A virtual Mac has no hardware HEVC encoder."))
    func findsTheHardwareHEVCEncoder() {
        #expect(HEVCVideoWriter.hasHardwareEncoder(), "every Apple silicon Mac has one")
    }

    @Test func scalesTheBitRateByPixelsFrom1080p() {
        #expect(HEVCVideoWriter.bitRate(width: 1920, height: 1080) == 1_000_000)
        #expect(HEVCVideoWriter.bitRate(width: 1280, height: 800) == 493_827)
        #expect(HEVCVideoWriter.bitRate(width: 2, height: 2) == 2)
    }

    @Test func fitsAnotherShapeInTheMiddle() {
        let frame = CGRect(x: 0, y: 0, width: 320, height: 200)
        #expect(
            HEVCVideoWriter.fitted(width: 100, height: 300, into: frame) == CGRect(x: 127, y: 0, width: 67, height: 200)
        )
        #expect(HEVCVideoWriter.fitted(width: 640, height: 400, into: frame) == frame)
    }
}

// A recording's video file: HEVC in fragmented MP4 on the hardware encoder, the first size kept, a budget and no file
// without a frame (ADR-0101 point 13).
@Suite(.timeLimit(.minutes(1)), .enabled(if: hasHardwareEncoder, "This Mac has no hardware HEVC encoder."))
final class HEVCVideoWriterTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-video-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    static func image(width: Int = 320, height: Int = 200, shade: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: CGFloat(shade % 256) / 255, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: (shade * 7) % width, y: 10, width: 20, height: 20))
        return context.makeImage()!
    }

    func writer(
        _ name: String = "video-1.mp4", maxBytes: UInt64 = 1 << 30, fragment: Duration = .seconds(10)
    ) throws -> HEVCVideoWriter {
        try HEVCVideoWriter(
            url: folder.appending(path: name), width: 320, height: 200, maxBytes: maxBytes, fragment: fragment)
    }

    // Frames at 5 a second from `start`, appended as the encoder takes them.
    func append(_ count: Int, to writer: HEVCVideoWriter, from start: Int = 0) async throws {
        for index in start..<(start + count) {
            try await append(Self.image(shade: index), at: .milliseconds(200 * index), to: writer)
        }
    }

    // False once the writer ended by itself.
    @discardableResult
    func append(_ image: CGImage, at time: Duration, to writer: HEVCVideoWriter) async throws -> Bool {
        while !writer.append(image, at: time) {
            guard writer.isWriting else { return false }
            try await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    static func samples(of url: URL) async throws -> (codec: FourCharCode?, size: CGSize, frames: Int, duration: Double)
    {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let (descriptions, size) = try await track.load(.formatDescriptions, .naturalSize)
        let frames = try await read(track, of: asset).reduce(0) { $0 + $1.count }
        let duration = try await asset.load(.duration).seconds
        return (descriptions.first.map(CMFormatDescriptionGetMediaSubType), size, frames, duration)
    }

    // Each sample's time, whether it is a key frame, and whether it is decoded when it is shown.
    static func timing(of url: URL) async throws -> [(time: Double, isKey: Bool, inOrder: Bool)] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        // A reader's markers hold no sample.
        return try await read(track, of: asset).filter { $0.count > 0 }.map { ($0.time, $0.isKey, $0.inOrder) }
    }

    struct Sample: Sendable {
        var count: Int
        var time: Double
        var isKey: Bool
        var inOrder: Bool
    }

    // copyNextSampleBuffer blocks its thread until CoreMedia read the sample, so the reads run on a thread of their own:
    // three of them on the cooperative pool of a 3-core runner held every thread of it for good.
    static func read(_ track: AVAssetTrack, of asset: AVAsset) async throws -> [Sample] {
        // Handed to the thread whole: nothing else uses them meanwhile.
        nonisolated(unsafe) let (asset, track) = (asset, track)
        let reading = TestThread {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            var samples: [Sample] = []
            while let buffer = output.copyNextSampleBuffer() {
                let attachments =
                    CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
                let (shown, decoded) = (buffer.presentationTimeStamp, buffer.decodeTimeStamp)
                samples.append(
                    Sample(
                        count: CMSampleBufferGetNumSamples(buffer), time: shown.seconds,
                        isKey: attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true,
                        inOrder: !decoded.isValid || decoded == shown))
            }
            guard reader.status == .completed else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            return samples
        }
        return try #require(try await reading.value(), "the reads did not end within 10 seconds")
    }

    @Test func writesAPlayableHEVCFile() async throws {
        let writer = try writer()
        try await append(60, to: writer)
        let summary = await writer.finish(.closed, until: nil)
        #expect(summary.end == .closed && summary.frames == 60, "\(summary)")
        #expect(summary.width == 320 && summary.height == 200 && summary.bytes == writer.bytes && summary.bytes > 0)
        #expect(abs(summary.duration - 12) < 0.01, "the last frame lasts its 1/5 s: \(summary.duration)")
        let read = try await Self.samples(of: writer.url)
        #expect(read.codec == kCMVideoCodecType_HEVC, "hvc1")
        #expect(read.size == CGSize(width: 320, height: 200) && read.frames == 60, "\(read)")
    }

    // A key frame at least each fragment, no frame decoded before an earlier one shows, and the file says its pixels
    // are sRGB, as the guest's screen and the recording's PNG screens are.
    @Test func keysEachFragmentWithoutReorderingInSRGB() async throws {
        let writer = try writer()
        try await append(80, to: writer)
        _ = await writer.finish(.closed, until: nil)
        let samples = try await Self.timing(of: writer.url)
        #expect(samples.count == 80 && samples.allSatisfy(\.inOrder), "\(samples)")
        let keys = samples.filter(\.isKey).map(\.time)
        #expect(keys.first == 0, "\(keys)")
        for (key, next) in zip(keys, keys.dropFirst() + [samples.last?.time ?? 0]) {
            #expect(next - key <= writer.fragment / .seconds(1), "key frames at \(keys)")
        }
        let track = try #require(try await AVURLAsset(url: writer.url).loadTracks(withMediaType: .video).first)
        let description = try #require(try await track.load(.formatDescriptions).first)
        let transfer = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
        #expect(
            transfer as? String == kCMFormatDescriptionTransferFunction_sRGB as String,
            "\(String(describing: transfer))")
    }

    @Test func scalesALaterSizeIntoTheFirst() async throws {
        let writer = try writer()
        #expect(writer.append(Self.image(width: 640, height: 400, shade: 1), at: .zero))
        #expect(try await append(Self.image(width: 100, height: 300, shade: 2), at: .milliseconds(200), to: writer))
        let summary = await writer.finish(.closed, until: nil)
        let read = try await Self.samples(of: writer.url)
        #expect(read.size == CGSize(width: 320, height: 200) && read.frames == 2 && summary.frames == 2, "\(read)")
    }

    // The writer cuts fragments as the time passes, so the frames come in real time, here for a 1-second fragment, until
    // the file holds it: a loaded runner's encoder and writer land it seconds later.
    @Test func keepsWhatWasWrittenBeforeAFragmentWhenNotFinished() async throws {
        var writer: HEVCVideoWriter? = try self.writer(fragment: .seconds(1))
        let url = try #require(writer?.url)
        let fragment = try #require(writer?.fragment)
        let started = ContinuousClock.now
        var index = 0
        while ContinuousClock.now - started < .seconds(30) {
            writer?.append(Self.image(shade: index), at: ContinuousClock.now - started)
            index += 1
            if ContinuousClock.now - started > fragment,
                let written = try? await AVURLAsset(url: url).load(.duration).seconds,
                written >= fragment / .seconds(1)
            {
                break
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        // As a worker that dies: nothing finishes the file.
        writer = nil
        let read = try await Self.samples(of: url)
        #expect(read.duration >= fragment / .seconds(1), "\(read)")
    }

    @Test func lastsUntilTheEndOfTheLastTimeItTookFrames() async throws {
        let writer = try writer()
        try await append(5, to: writer)
        let summary = await writer.finish(.closed, until: .seconds(4))
        #expect(summary.duration == 4 && summary.frames == 5)
        let read = try await Self.samples(of: writer.url)
        #expect(abs(read.duration - 4) < 0.05 && read.frames == 5, "\(read)")
    }

    @Test func makesAFileOnlyItsOwnerReads() throws {
        let writer = try writer()
        let attributes = try FileManager.default.attributesOfItem(atPath: writer.url.path(percentEncoded: false))
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func endsByItselfAtItsBudget() async throws {
        let writer = try writer(maxBytes: 1000)
        #expect(!writer.append(Self.image(shade: 1), at: .zero))
        #expect(writer.end == .capped && !writer.isWriting)
        let summary = await writer.finish(.closed, until: nil)
        #expect(summary.end == .capped && summary.frames == 0 && summary.bytes == 0)
    }

    // The file's size counts once a fragment lands; the room kept for what the encoder holds keeps the whole file
    // within the budget. On 1-second fragments and 1 KiB past the room, so that the first to land ends it.
    @Test func stopsWithinItsBudgetWhileItWrites() async throws {
        let fragment = Duration.seconds(1)
        let maxBytes =
            HEVCVideoWriter.reserve(bitRate: HEVCVideoWriter.bitRate(width: 320, height: 200), fragment: fragment)
            + 1024
        let writer = try writer(maxBytes: maxBytes, fragment: fragment)
        let started = ContinuousClock.now
        var index = 0
        while writer.isWriting, ContinuousClock.now - started < .seconds(40) {
            writer.append(Self.image(shade: index), at: ContinuousClock.now - started)
            index += 1
            try await Task.sleep(for: .milliseconds(200))
        }
        #expect(writer.end == .capped)
        let summary = await writer.finish(.closed, until: nil)
        #expect(summary.end == .capped && summary.frames > 0, "\(summary)")
        #expect(summary.bytes <= maxBytes, "\(summary.bytes) bytes for a budget of \(maxBytes)")
        let read = try await Self.samples(of: writer.url)
        #expect(read.frames == summary.frames, "\(read)")
    }

    @Test func leavesNoFileWithoutAFrame() async throws {
        let writer = try writer()
        let summary = await writer.finish(.closed, until: .seconds(3))
        #expect(summary.frames == 0 && summary.bytes == 0 && summary.end == .closed)
        #expect(!FileManager.default.fileExists(atPath: writer.url.path(percentEncoded: false)))
    }

    @Test func takesNoFrameOutOfOrder() throws {
        let writer = try writer()
        #expect(writer.append(Self.image(shade: 1), at: .seconds(1)))
        #expect(!writer.append(Self.image(shade: 2), at: .seconds(1)))
        #expect(!writer.append(Self.image(shade: 3), at: .milliseconds(500)))
    }

    @Test func evensOddSizes() throws {
        let writer = try HEVCVideoWriter(
            url: folder.appending(path: "odd.mp4"), width: 321, height: 201, maxBytes: 1 << 30)
        #expect(writer.width == 320 && writer.height == 200)
    }
}
