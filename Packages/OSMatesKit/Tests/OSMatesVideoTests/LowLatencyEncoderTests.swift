import CoreVideo
import Foundation
import OSMatesTesting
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

    // Low-latency rate control has VideoToolbox list the Mac's cameras through CoreMediaIO, whose answer a hosted
    // runner may never send: the session is made on a thread of its own, so such a wait fails the test, and `make
    // test-swift` runs these suites in a process of their own, as every later session of the process waits too.
    static func encoder(
        width: Int, height: Int, bitRate: Double, generation: UInt64,
        handler: @escaping LowLatencyEncoder.Handler = { _ in }
    ) async throws -> LowLatencyEncoder {
        let making = TestThread {
            try LowLatencyEncoder(
                width: width, height: height, bitRate: bitRate, interval: .milliseconds(33), generation: generation,
                handler: handler)
        }
        return try #require(try await making.value(within: .seconds(50)), "VideoToolbox made no session in 50 s")
    }

    @Test func aKeyFrameComesOnlyWhenAskedAndCarriesItsParameterSets() async throws {
        let outputs = Mutex<[LowLatencyEncoder.Output]>([])
        let (done, finished) = AsyncStream<Void>.makeStream()
        let encoder = try await Self.encoder(width: 1280, height: 800, bitRate: 4_000_000, generation: 7) { encoded in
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

    @Test func sidesBecomeEvenFor420() async throws {
        let encoder = try await Self.encoder(width: 1281, height: 801, bitRate: 1_000_000, generation: 1)
        #expect(encoder.width == 1280 && encoder.height == 800)
    }
}
