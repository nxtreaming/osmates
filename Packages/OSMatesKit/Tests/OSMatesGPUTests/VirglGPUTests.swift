import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesGPU

// The device on its renderer's thread: replies come back from it, and fences complete by its polling alone.
@Suite(.timeLimit(.minutes(1))) struct VirglGPUTests {
    typealias R = GPURequests

    final class Replies: Sendable {
        let list = Mutex<[Data]>([])
        let arrived = DispatchSemaphore(value: 0)

        func take(_ reply: Data) {
            list.withLock { $0.append(reply) }
            arrived.signal()
        }

        func wait(for count: Int) -> [Data] {
            for _ in 0..<count {
                guard arrived.wait(timeout: .now() + 10) == .success else { break }
            }
            return list.withLock { $0 }
        }
    }

    func started(_ renderer: FakeGPURenderer) throws -> VirglGPU {
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        try gpu.start { renderer }
        return gpu
    }

    // Nothing signals the fences but the renderer's polling, which runs while they wait.
    @Test func pollsUntilItsFencesComplete() throws {
        let renderer = FakeGPURenderer()
        renderer.update { $0.signalsOnPoll = true }
        let gpu = try started(renderer)
        defer { gpu.stop() }
        let replies = Replies()
        gpu.execute(R.contextCreate(1), on: .control, reply: replies.take)
        for fence: UInt64 in 1...3 {
            gpu.execute(R.submit(1, [0], fence: fence), on: .control, reply: replies.take)
        }
        let delivered = replies.wait(for: 4)
        #expect(delivered.map(R.fence) == [nil, 1, 2, 3])
        #expect(renderer.current.polls > 0)
        #expect(gpu.counters.pendingFences == 0)
    }

    // Without fences waiting the thread sleeps: it polls no more.
    @Test func sleepsWithoutFences() throws {
        let renderer = FakeGPURenderer()
        let gpu = try started(renderer)
        defer { gpu.stop() }
        let replies = Replies()
        gpu.execute(R.create2D(1), on: .control, reply: replies.take)
        #expect(replies.wait(for: 1).map(R.type) == [0x1100])
        let polls = renderer.current.polls
        Thread.sleep(forTimeInterval: 0.05)
        #expect(renderer.current.polls == polls)
    }

    @Test func aResetWaitsAndDropsWhatWaits() throws {
        let renderer = FakeGPURenderer()
        let gpu = try started(renderer)
        defer { gpu.stop() }
        let replies = Replies()
        gpu.execute(R.contextCreate(1), on: .control, reply: replies.take)
        gpu.execute(R.submit(1, [0], fence: 5), on: .control, reply: replies.take)
        _ = replies.wait(for: 1)
        gpu.reset()
        #expect(renderer.current.resets == 1 && renderer.current.contexts.isEmpty)
        #expect(gpu.counters.pendingFences == 0 && gpu.counters.resets == 1)
        #expect(replies.list.withLock { $0.count } == 1)
    }

    // A fenced refusal waits for its fence as any fenced request does.
    @Test func refusalsGoThroughTheDevice() throws {
        let renderer = FakeGPURenderer()
        renderer.update { $0.signalsOnPoll = true }
        let gpu = try started(renderer)
        defer { gpu.stop() }
        let replies = Replies()
        let header = GPURequest.Header(type: 0x0208, flags: 1, fence: 9)
        gpu.refuse(header, with: GPUResponse.unspecified, reply: replies.take)
        #expect(replies.wait(for: 1).map(R.type) == [0x1200])
        #expect(gpu.counters.refused == 1)
    }

    @Test func aStoppedGPUAnswersAtOnce() throws {
        let gpu = try started(FakeGPURenderer())
        gpu.stop()
        gpu.stop()
        let replies = Replies()
        gpu.execute(R.create2D(1), on: .control, reply: replies.take)
        #expect(replies.wait(for: 1).map(R.type) == [0x1200])
        #expect(gpu.counters == GPUCounters())
    }

    // The region answers inside its call, as the framework could on another thread: the answer still comes back on
    // the renderer's thread after the request that asked, and the request behind it waits.
    @Test func answersAMapOnTheRenderersThread() throws {
        let renderer = FakeGPURenderer()
        let region = FakeGPUSharedMemory(size: 1 << 20)
        region.update { $0.answersAtOnce = true }
        let gpu = try started(renderer)
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        gpu.attach(sharedMemory: region)
        let replies = Replies()
        gpu.execute(R.contextCreate(1, contextInit: 2), on: .control, reply: replies.take)
        gpu.execute(R.createBlob(2), on: .control, reply: replies.take)
        gpu.execute(R.mapBlob(2, at: 0), on: .control, reply: replies.take)
        gpu.execute(R.request(R.header(0x0100)), on: .control, reply: replies.take)
        #expect(replies.wait(for: 4).map(R.type) == [0x1100, 0x1100, 0x1106, 0x1101])
        #expect(gpu.counters.mappedBytes == 16384 && gpu.capsets == [1, 2])
        gpu.execute(R.unmapBlob(2), on: .control, reply: replies.take)
        #expect(replies.wait(for: 1).last.map(R.type) == 0x1100)
        #expect(renderer.current.maps.isEmpty && region.current.mapped.isEmpty)
        #expect(renderer.current.violations.isEmpty && region.current.violations.isEmpty)
    }

    // A reset with the region still showing a blob returns at once; the renderer lets go once the region unmapped it.
    @Test func aResetDoesNotWaitForTheRegion() throws {
        let renderer = FakeGPURenderer()
        let region = FakeGPUSharedMemory(size: 1 << 20)
        let gpu = try started(renderer)
        defer { gpu.stop() }
        gpu.driverReady(features: .offered)
        gpu.attach(sharedMemory: region)
        let replies = Replies()
        gpu.execute(R.contextCreate(1, contextInit: 2), on: .control, reply: replies.take)
        gpu.execute(R.createBlob(2), on: .control, reply: replies.take)
        gpu.execute(R.mapBlob(2, at: 0), on: .control, reply: replies.take)
        _ = replies.wait(for: 2)
        #expect(Self.until { region.waitingCount == 1 }, "the map reached the region")
        region.answer()
        _ = replies.wait(for: 1)
        gpu.reset()
        #expect(renderer.current.resets == 0 && region.waitingCount == 1)
        gpu.execute(R.create2D(1), on: .control, reply: replies.take)
        region.answer()
        #expect(replies.wait(for: 1).last.map(R.type) == 0x1100)
        #expect(renderer.current.resets == 1 && renderer.current.violations.isEmpty)
    }

    // Polls for at most ten seconds.
    static func until(_ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: 10)
        while !condition() {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return true
    }

    struct Refusal: Error {}

    @Test func aRendererThatDoesNotStartStopsTheGPU() {
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil)
        #expect(throws: GPUStartError.self) { try gpu.start { throw Refusal() } }
        let replies = Replies()
        gpu.execute(R.create2D(1), on: .control, reply: replies.take)
        #expect(replies.wait(for: 1).map(R.type) == [0x1200])
    }
}
