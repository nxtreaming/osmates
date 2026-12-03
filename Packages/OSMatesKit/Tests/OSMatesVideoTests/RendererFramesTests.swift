import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesVideo

// The viewing Mac's decoder on a display layer's renderer: this Mac's encoder's frames admitted in order, an avcC it
// can't decode with reported, and what no sample buffer holds asking for a flush (ADR-0174 point 11).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct RendererFramesTests {
    static let size = ViewPixels(width: 320, height: 240)

    static func canvas(shade: UInt8) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        let made = try #require(buffer)
        CVPixelBufferLockBaseAddress(made, [])
        if let base = CVPixelBufferGetBaseAddress(made) {
            memset(base, Int32(shade), CVPixelBufferGetBytesPerRow(made) * size.height)
        }
        CVPixelBufferUnlockBaseAddress(made, [])
        return made
    }

    // A key frame and the frames after it, with the key frame's parameter sets as the view's `stream`.
    static func encoded(_ count: Int) async throws -> (ViewStreamFormat, [ViewFrame]) {
        let outputs = Mutex<[LowLatencyEncoder.Output]>([])
        let (done, finished) = AsyncStream<Void>.makeStream()
        let encoder = try LowLatencyEncoder(
            width: size.width, height: size.height, bitRate: 1_000_000, interval: .milliseconds(33), generation: 1
        ) { encoded in
            guard case .success(let output) = encoded.result else { return }
            let made = outputs.withLock { outputs in
                outputs.append(output)
                return outputs.count
            }
            if made == count { finished.yield() }
        }
        defer { encoder.invalidate() }
        for index in 0..<count {
            try encoder.encode(
                try canvas(shade: UInt8(truncatingIfNeeded: 20 + index * 40)), reservation: UInt64(index + 1),
                keyFrame: index == 0)
            // The pool holds 4; each frame is encoded before the next is filled, as a view's are.
            while outputs.withLock({ $0.count }) <= index {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        for await _ in done { break }
        let made = outputs.withLock { $0 }.sorted { $0.reservation < $1.reservation }
        let format = ViewStreamFormat(size: size, parameterSets: try #require(made.first?.parameterSets))
        let frames = made.map { output in
            ViewFrame(
                sequence: output.reservation, epoch: DisplayEpoch(rawValue: 1), display: size, mode: size,
                isKeyFrame: output.isKeyFrame, data: output.data)
        }
        return (format, frames)
    }

    final class Troubles: Sendable {
        let seen = Mutex<[DecoderTrouble]>([])

        func follow(_ decoder: any ShownFrames) async -> Task<Void, Never> {
            let stream = await decoder.trouble()
            return Task { for await trouble in stream { seen.withLock { $0.append(trouble) } } }
        }

        var all: [DecoderTrouble] { seen.withLock { $0 } }
    }

    // The synchronizer's receiver of macOS 27 and the renderer's queue before it, which macOS 27 keeps (ADR-0221).
    nonisolated static let macOSes = [HostMacOS.floor, HostMacOS.everyFeature]

    @Test(arguments: macOSes)
    func framesFromThisMacsEncoderAreAdmittedInOrder(macOS: HostMacOS) async throws {
        let (format, frames) = try await Self.encoded(3)
        #expect(frames.map(\.isKeyFrame) == [true, false, false])
        let decoder = RendererFrames.showing(in: AVSampleBufferDisplayLayer(), macOS: macOS)
        let troubles = Troubles()
        let following = await troubles.follow(decoder)

        for frame in frames {
            #expect(await decoder.admit(frame, format: format) == .admitted, "frame \(frame.sequence)")
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(troubles.all.isEmpty)
        await decoder.end()
        following.cancel()
    }

    // The system takes an avcC it can't decode with, then says so; the next frame comes back with its failures, and
    // after a flush the key frame under the stream's own avcC shows again.
    @Test(arguments: macOSes)
    func parameterSetsTheDecoderCantUseAreReportedAndAFlushMendsThem(macOS: HostMacOS) async throws {
        let (format, frames) = try await Self.encoded(2)
        let decoder = RendererFrames.showing(in: AVSampleBufferDisplayLayer(), macOS: macOS)
        let troubles = Troubles()
        let following = await troubles.follow(decoder)
        let broken = ViewStreamFormat(size: Self.size, parameterSets: Data([0x01, 0x64, 0x00]))

        #expect(await decoder.admit(frames[0], format: broken) == .admitted)
        try await eventually(timeout: .seconds(10)) { troubles.all == [.decodeFailed] }
        #expect(await decoder.admit(frames[1], format: broken) == .admittedWithDecodeFailures)
        try await eventually(timeout: .seconds(10)) { troubles.all == [.decodeFailed, .decodeFailed] }

        await decoder.flush()
        #expect(await decoder.admit(frames[0], format: format) == .admitted)
        #expect(await decoder.admit(frames[1], format: format) == .admitted)
        try await Task.sleep(for: .milliseconds(300))
        #expect(troubles.all.count == 2, "\(troubles.all)")
        await decoder.end()
        following.cancel()
    }

    // A frame no sample buffer holds never reaches the receiver.
    @Test(arguments: macOSes)
    func dataTheSystemWontTakeAsksForAFlush(macOS: HostMacOS) async throws {
        let (format, frames) = try await Self.encoded(1)
        let decoder = RendererFrames.showing(in: AVSampleBufferDisplayLayer(), macOS: macOS)
        var empty = frames[0]
        empty.data = Data()

        #expect(await decoder.admit(empty, format: format) == .needsFlush)
        #expect(await decoder.admit(frames[0], format: format) == .admitted)
        await decoder.end()
    }
}
