import CoreAudioTypes
import Foundation
import OSMatesAudioRealtime
import Synchronization
import Testing

@Suite struct SampleRingTests {
    // The ring is the two threads' to share, as the guest's packets and Core Audio's render share it.
    struct Handle: @unchecked Sendable {
        let ring: OpaquePointer
    }

    final class Stop: Sendable {
        private let stopped = Mutex(false)

        var isSet: Bool { stopped.withLock { $0 } }

        func set() {
            stopped.withLock { $0 = true }
        }
    }

    // Runs `body` on a thread of its own and waits for its end; a cancellation asks it to stop.
    static func onThread<Value: Sendable>(_ stop: Stop, _ body: @escaping @Sendable () -> Value) async -> Value {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Thread { continuation.resume(returning: body()) }.start()
            }
        } onCancel: {
            stop.set()
        }
    }

    @Test func wrapsAroundAndCounts() throws {
        let ring = try #require(OSMSampleRingCreate(8, 2))
        defer { OSMSampleRingDestroy(ring) }
        var written: [Float] = (0..<12).map(Float.init)
        #expect(OSMSampleRingWrite(ring, &written, 6) == 6)
        var read = [Float](repeating: 0, count: 8)
        #expect(OSMSampleRingRead(ring, &read, 4) == 4)
        #expect(read == (0..<8).map(Float.init))
        var more: [Float] = (12..<24).map(Float.init)
        // Two frames are left and six fit.
        #expect(OSMSampleRingWrite(ring, &more, 6) == 6)
        #expect(OSMSampleRingCount(ring) == 8)
        #expect(OSMSampleRingWrite(ring, &more, 1) == 0)
        var rest = [Float](repeating: 0, count: 16)
        #expect(OSMSampleRingRead(ring, &rest, 8) == 8)
        #expect(rest == (8..<24).map(Float.init))
    }

    @Test func countsEachGapOnce() throws {
        let ring = try #require(OSMSampleRingCreate(64, 1))
        defer { OSMSampleRingDestroy(ring) }
        var frames = [Float](repeating: 1, count: 16)
        var out = [Float](repeating: 0, count: 16)
        // Empty before the first frames: no gap yet.
        #expect(OSMSampleRingRead(ring, &out, 16) == 0)
        _ = OSMSampleRingWrite(ring, &frames, 16)
        #expect(OSMSampleRingRead(ring, &out, 16) == 16)
        for _ in 0..<5 {
            _ = OSMSampleRingRead(ring, &out, 16)
        }
        #expect(OSMSampleRingUnderruns(ring) == 1)
        _ = OSMSampleRingWrite(ring, &frames, 16)
        _ = OSMSampleRingRead(ring, &out, 16)
        _ = OSMSampleRingRead(ring, &out, 16)
        #expect(OSMSampleRingUnderruns(ring) == 2)
    }

    // A producer and a consumer thread, as the guest's packets and Core Audio's render: nothing lost or reordered over
    // about 240 turns of the ring.
    @Test(.timeLimit(.minutes(1))) func carriesAMillionFramesBetweenTwoThreads() async throws {
        let ring = try #require(OSMSampleRingCreate(4096, 1))
        defer { OSMSampleRingDestroy(ring) }
        let total = 1_000_000
        let handle = Handle(ring: ring)
        let stop = Stop()
        // Both sides spin on threads of their own, so the ring is freed only once both ended.
        async let produced: Void = Self.onThread(stop) {
            var next = 0
            var chunk = [Float](repeating: 0, count: 480)
            while next < total, !stop.isSet {
                let count = min(chunk.count, total - next)
                for index in 0..<count { chunk[index] = Float(next + index) }
                let written = Int(OSMSampleRingWrite(handle.ring, &chunk, UInt32(count)))
                next += written
                if written == 0 { sched_yield() }
            }
        }
        let (expected, inOrder) = await Self.onThread(stop) {
            var expected = 0
            var chunk = [Float](repeating: 0, count: 256)
            var inOrder = true
            while expected < total, !stop.isSet {
                let read = Int(OSMSampleRingRead(handle.ring, &chunk, UInt32(chunk.count)))
                for index in 0..<read where chunk[index] != Float(expected + index) {
                    inOrder = false
                }
                expected += read
                if read == 0 { sched_yield() }
            }
            return (expected, inOrder)
        }
        await produced
        #expect(inOrder)
        #expect(expected == total)
    }

    // A Mac input of 18 channels, interleaved or not: only the first reaches the ring, at its level.
    @Test(arguments: [true, false]) func takesTheFirstChannelAlone(interleaved: Bool) throws {
        let ring = try #require(OSMSampleRingCreate(1024, 1))
        defer { OSMSampleRingDestroy(ring) }
        let channels = 18
        let frames = 480
        let sine = (0..<frames).map { Float(sin(2 * Double.pi * 1000 * Double($0) / 48000)) }
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<channels * frames).map { _ in Float.random(in: -1...1, using: &generator) }
        let list = AudioBufferList.allocate(maximumBuffers: interleaved ? 1 : channels)
        defer { free(list.unsafeMutablePointer) }
        var storage: [UnsafeMutablePointer<Float>] = []
        defer {
            for buffer in storage {
                buffer.deallocate()
            }
        }
        if interleaved {
            let data = UnsafeMutablePointer<Float>.allocate(capacity: channels * frames)
            for frame in 0..<frames {
                for channel in 0..<channels {
                    data[frame * channels + channel] = channel == 0 ? sine[frame] : noise[frame * channels + channel]
                }
            }
            storage.append(data)
            list[0] = AudioBuffer(
                mNumberChannels: UInt32(channels), mDataByteSize: UInt32(channels * frames * 4), mData: data)
        } else {
            for channel in 0..<channels {
                let data = UnsafeMutablePointer<Float>.allocate(capacity: frames)
                for frame in 0..<frames {
                    data[frame] = channel == 0 ? sine[frame] : noise[frame * channels + channel]
                }
                storage.append(data)
                list[channel] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: data)
            }
        }
        OSMCopyFirstChannel(ring, list.unsafePointer, UInt32(frames))
        var read = [Float](repeating: 0, count: frames)
        #expect(OSMSampleRingRead(ring, &read, UInt32(frames)) == UInt32(frames))
        #expect(read == sine)
    }

    // The source node's side: each buffer takes its channel, zeros past the frames there are.
    @Test func fillsDeinterleavedBuffersAndZerosTheRest() throws {
        let ring = try #require(OSMSampleRingCreate(64, 2))
        defer { OSMSampleRingDestroy(ring) }
        var frames: [Float] = [1, -1, 2, -2, 3, -3]
        _ = OSMSampleRingWrite(ring, &frames, 3)
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        let left = UnsafeMutablePointer<Float>.allocate(capacity: 5)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 5)
        defer {
            left.deallocate()
            right.deallocate()
        }
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 20, mData: left)
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 20, mData: right)
        OSMSampleRingReadInto(ring, list.unsafeMutablePointer, 5)
        #expect(Array(UnsafeBufferPointer(start: left, count: 5)) == [1, 2, 3, 0, 0])
        #expect(Array(UnsafeBufferPointer(start: right, count: 5)) == [-1, -2, -3, 0, 0])
        #expect(OSMSampleRingCount(ring) == 0)
    }
}
