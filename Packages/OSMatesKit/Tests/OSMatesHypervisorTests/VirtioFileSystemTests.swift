import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The virtio-fs device as viofs and Linux's virtiofs drive it, with a file server the test plays (VIRTIO 1.3, 5.11,
// ADR-0043).
@Suite(.timeLimit(.minutes(1))) struct VirtioFileSystemTests {
    // Answers each request with its bytes reversed, and can hold a request until released.
    final class FakeServer: Sendable {
        struct State {
            var requests: [[UInt8]] = []
            // How many sessions had ended when each request came.
            var endedBefore: [Int] = []
            var sessionsEnded = 0
            var holdsNext = false
            var shares: [[SharedFolder]] = []
            var session = Data("session".utf8)
            var restoredSessions: [Data] = []
        }

        let state = Mutex(State())
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)

        var server: HypervisorEngine.FileServer {
            HypervisorEngine.FileServer(
                maximumRequest: 1 << 16, maximumReply: 1 << 16,
                handle: { request, reply in self.handle(request, reply) },
                endSession: { self.state.withLock { $0.sessionsEnded += 1 } },
                setShares: { shares, _ in
                    self.state.withLock { $0.shares.append(shares) }
                    return shares.map { ShareStatus(share: $0) }
                },
                saveSession: { self.state.withLock { $0.session } },
                restoreSession: { data in self.state.withLock { $0.restoredSessions.append(data) } })
        }

        private func handle(_ request: UnsafeRawBufferPointer, _ reply: UnsafeMutableRawBufferPointer) -> Int {
            let holds = state.withLock { state in
                state.requests.append([UInt8](request))
                state.endedBefore.append(state.sessionsEnded)
                defer { state.holdsNext = false }
                return state.holdsNext
            }
            if holds {
                entered.signal()
                _ = gate.wait(timeout: .now() + 10)
            }
            let answer = [UInt8](request.reversed()).prefix(reply.count)
            reply.copyBytes(from: answer)
            return answer.count
        }

        var requests: [[UInt8]] { state.withLock { $0.requests } }
        var endedBefore: [Int] { state.withLock { $0.endedBefore } }
        var sessionsEnded: Int { state.withLock { $0.sessionsEnded } }
    }

    let driver = VirtioDriver()
    let files = FakeServer()
    let device: VirtioFileSystem

    init() {
        let sender = driver.interruptSender
        device = VirtioFileSystem(
            memory: driver.memory, server: files.server, interruptLine: sender.line, sendMessage: sender.message)
        driver.attach(device)
    }

    static let features = VirtioPCIFunction.version1 | VirtioPCIFunction.indirectDescriptors

    @Test func describesItself() {
        #expect(device.readConfiguration(at: 0, width: 4) == 0x105A_1AF4, "virtio-fs, non-transitional")
        #expect(device.readConfiguration(at: 0x08, width: 4) >> 8 == 0x01_8000, "other mass storage")
        let tag = (0..<36).map { UInt8(driver.configuration(UInt64($0), width: 1)) }
        #expect(tag == Array("osmates".utf8) + [UInt8](repeating: 0, count: 29))
        #expect(driver.configuration(36, width: 4) == 1, "one request queue")
        #expect(driver.offeredFeatures == Self.features | VirtioPCIFunction.eventIndex)
        #expect(driver.common(0x12, width: 2) == 2, "the high-priority queue and the request queue")
        for (queue, size) in [(0, 256), (1, 1024)] {
            driver.setCommon(0x16, UInt64(queue), width: 2)
            #expect(driver.common(0x18, width: 2) == UInt64(size))
        }
    }

    @Test func answersRequestsOffTheVCPU() {
        driver.start(features: Self.features, queueSizes: [256, 1024])
        let reply = driver.room(64)
        driver.post(on: 1, readable: [driver.buffer([1, 2, 3]), driver.buffer([4])], writable: [reply])
        driver.notify(1)
        device.drain()
        #expect(files.requests == [[1, 2, 3, 4]], "the request's buffers, together")
        #expect(driver.used(on: 1).map(\.written) == [4])
        #expect(driver.read(reply, count: 4) == [4, 3, 2, 1])
    }

    // viofs puts a request of many pages in an indirect table; FORGET on the high-priority queue gets no reply.
    @Test func takesIndirectRequestsAndRequestsWithoutAReply() {
        driver.start(features: Self.features, queueSizes: [256, 1024])
        let pages = (0..<300).map { _ in driver.room(16) }
        driver.post(on: 1, readable: [driver.buffer([9, 8])], writable: pages, indirect: true)
        driver.post(on: 0, readable: [driver.buffer([2, 0, 0, 0])])
        driver.notify(1)
        driver.notify(0)
        device.drain()
        #expect(driver.used(on: 1).map(\.written) == [2])
        #expect(driver.read(pages[0], count: 2) == [8, 9])
        #expect(driver.used(on: 0).map(\.written) == [0])
    }

    // A reply that comes after the driver reset the device is not written, and the server's session ends after it.
    @Test func aResetDropsTheReplyAndEndsTheSession() {
        driver.start(features: Self.features, queueSizes: [256, 1024])
        device.drain()
        let ended = files.sessionsEnded
        files.state.withLock { $0.holdsNext = true }
        let reply = driver.room(16)
        driver.post(on: 1, readable: [driver.buffer([1, 2])], writable: [reply])
        driver.notify(1)
        #expect(files.entered.wait(timeout: .now() + 10) == .success)
        driver.setCommon(0x14, 0, width: 1)
        files.gate.signal()
        device.drain()
        #expect(driver.usedIndex(on: 1) == 0)
        #expect(driver.read(reply) == [UInt8](repeating: 0, count: 16))
        #expect(files.sessionsEnded == ended + 1)
    }

    // A pass queued while one runs serves the requests after the reset, whose session must outlive the reset's end.
    @Test func aPassQueuedBeforeAResetKeepsTheSessionAfterIt() {
        driver.start(features: Self.features, queueSizes: [256, 1024])
        device.drain()
        let ended = files.sessionsEnded
        files.state.withLock { $0.holdsNext = true }
        driver.post(on: 1, readable: [driver.buffer([1])], writable: [driver.room(16)])
        driver.notify(1)
        #expect(files.entered.wait(timeout: .now() + 10) == .success)
        driver.post(on: 1, readable: [driver.buffer([2])], writable: [driver.room(16)])
        driver.notify(1)
        driver.start(features: Self.features, queueSizes: [256, 1024])
        let reply = driver.room(16)
        driver.post(on: 1, readable: [driver.buffer([3, 4])], writable: [reply])
        driver.notify(1)
        files.gate.signal()
        device.drain()
        #expect(files.requests == [[1], [3, 4]], "the request before the reset is gone with its queue")
        #expect(driver.read(reply, count: 2) == [4, 3])
        #expect(files.sessionsEnded == ended + 1)
        #expect(files.endedBefore.last == ended + 1, "the session ended before the request after the reset")
    }

    @Test func stopsWithTheMachine() {
        driver.start(features: Self.features, queueSizes: [256, 1024])
        device.drain()
        let ended = files.sessionsEnded
        device.stop()
        driver.post(on: 1, readable: [driver.buffer([1])], writable: [driver.room(4)])
        driver.notify(1)
        device.drain()
        #expect(files.requests.isEmpty)
        #expect(files.sessionsEnded == ended + 1)
    }
}
