import Foundation
import OSMatesGPU
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesScanout

// The stream reads the scanout at its size while it changes, one read at a time, and notes a still one as drawn.
@Suite(.timeLimit(.minutes(1))) struct ScanoutStreamTests {
    static let timing = ScanoutStream.Timing(interval: .milliseconds(5), stillInterval: .milliseconds(20))

    final class Taken: Sendable {
        let reads = Mutex<[GPUPixels]>([])
        let stills = Mutex(0)

        var delivery: ScanoutStream.Delivery {
            ScanoutStream.Delivery(
                queue: DispatchQueue(label: "com.osmates.tests.scanout-stream"),
                take: { pixels in self.reads.withLock { $0.append(pixels) } },
                noteStill: { self.stills.withLock { $0 += 1 } })
        }
    }

    let source = FakeScanoutSource()
    let taken = Taken()

    func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    @Test func readsWhatIsNewAtItsSize() async throws {
        let stream = ScanoutStream(
            source: source, width: 32, height: 24, timing: Self.timing, delivery: taken.delivery)
        defer { stream.stop() }
        try await eventually { taken.reads.withLock { $0.count } == 1 }
        let first = try #require(taken.reads.withLock { $0.first })
        #expect(first.width == 32 && first.height == 24 && first.bytes.prefix(4) == Data([0x40, 0x80, 0xC0, 0xFF]))
        try await eventually { taken.stills.withLock { $0 } >= 2 }
        #expect(source.current.reads.count == 1, "a still scanout is not read again")

        source.draw()
        try await eventually { source.current.reads.count == 2 }
        let updated = await withCheckedContinuation { continuation in
            stream.update(width: 16, height: 12) { continuation.resume(returning: $0) }
        }
        #expect(updated)
        try await eventually { source.current.reads.last?.width == 16 }
        #expect(source.current.reads.last?.height == 12, "a new size is read at once")
    }

    @Test func aStoppedStreamReadsNothing() async throws {
        let stream = ScanoutStream(
            source: source, width: 8, height: 6, timing: Self.timing, delivery: taken.delivery)
        try await eventually { source.current.reads.count == 1 }
        stream.stop()
        try await Task.sleep(for: .milliseconds(20))
        let reads = source.current.reads.count
        source.draw()
        try await Task.sleep(for: .milliseconds(50))
        #expect(source.current.reads.count == reads)
    }

    @Test func aFailedReadGivesNothing() async throws {
        source.update { $0.failsReads = true }
        let stream = ScanoutStream(
            source: source, width: 8, height: 6, timing: Self.timing, delivery: taken.delivery)
        defer { stream.stop() }
        try await eventually { taken.stills.withLock { $0 } >= 1 }
        #expect(taken.reads.withLock { $0.isEmpty })
    }

    // B8G8R8A8 rows from the top, of which the alpha byte means nothing.
    @Test func pixelsAreAnImageOfTheirSize() throws {
        let bytes = Data([0x40, 0x80, 0xC0, 0x00] + [UInt8](repeating: 0, count: 20))
        let pixels = GPUPixels(bytes: bytes, width: 3, height: 2)
        let image = try #require(pixels.image)
        #expect(image.width == 3 && image.height == 2 && image.bytesPerRow == 12)
        #expect(image.alphaInfo == .noneSkipFirst && image.bitmapInfo.contains(.byteOrder32Little))
    }
}
