import CoreVideo
import Foundation
import Synchronization
import Testing

@testable import OSMatesVideo

// A view's encoder on this Mac's hardware: a key frame only when asked, with its parameter sets, and the pool's bound
// (ADR-0174).
@Suite(.timeLimit(.minutes(1))) struct LowLatencyEncoderTests {
    func canvas(width: Int, height: Int, shade: UInt8) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        let made = try #require(buffer)
        CVPixelBufferLockBaseAddress(made, [])
        if let base = CVPixelBufferGetBaseAddress(made) {
            memset(base, Int32(shade), CVPixelBufferGetBytesPerRow(made) * height)
        }
        CVPixelBufferUnlockBaseAddress(made, [])
        return made
    }

    @Test func aKeyFrameComesOnlyWhenAskedAndCarriesItsParameterSets() async throws {
        let outputs = Mutex<[LowLatencyEncoder.Output]>([])
        let (done, finished) = AsyncStream<Void>.makeStream()
        let encoder = try LowLatencyEncoder(
            width: 1280, height: 800, bitRate: 4_000_000, interval: .milliseconds(33), generation: 7
        ) { encoded in
            if case .success(let output) = encoded.result {
                let count = outputs.withLock { outputs in
                    outputs.append(output)
                    return outputs.count
                }
                if count == 3 { finished.yield() }
            }
        }
        for (index, shade) in [UInt8(10), 80, 160].enumerated() {
            try encoder.encode(
                try canvas(width: 2560, height: 1600, shade: shade), reservation: UInt64(index + 1),
                keyFrame: index == 0)
        }
        for await _ in done { break }
        let made = outputs.withLock { $0 }.sorted { $0.reservation < $1.reservation }
        #expect(made.map(\.isKeyFrame) == [true, false, false])
        #expect(made.allSatisfy { $0.generation == 7 && !$0.data.isEmpty })
        #expect(made[0].parameterSets?.first == 1, "an AVCDecoderConfigurationRecord")
        #expect(made[1].parameterSets == nil)
        encoder.invalidate()
        #expect(throws: LowLatencyEncoder.Failure.invalidated) {
            try encoder.encode(try canvas(width: 64, height: 64, shade: 0), reservation: 9, keyFrame: false)
        }
    }

    @Test func sidesBecomeEvenFor420() throws {
        let encoder = try LowLatencyEncoder(
            width: 1281, height: 801, bitRate: 1_000_000, interval: .milliseconds(33), generation: 1
        ) { _ in }
        #expect(encoder.width == 1280 && encoder.height == 800)
    }
}
