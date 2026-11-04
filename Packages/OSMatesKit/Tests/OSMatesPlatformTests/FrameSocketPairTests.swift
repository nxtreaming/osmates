import Darwin
import Foundation
import Synchronization
import Testing

@testable import OSMatesPlatform

// The guest's end stands in for Virtualization.framework, a link of closures for the filter's port.
@Suite(.timeLimit(.minutes(1)))
struct FrameSocketPairTests {
    final class Link: @unchecked Sendable {
        let written = Mutex<[[UInt8]]>([])
        let batches = Mutex<[Int]>([])
        let waiting = Mutex<[[UInt8]]>([])
        let handler = Mutex<(@Sendable () -> Void)?>(nil)

        var link: FrameSocketPair.Link {
            FrameSocketPair.Link(
                maximumFrameSize: 2048, readLimit: 8,
                write: { [self] frames in
                    batches.withLock { $0.append(frames.count) }
                    written.withLock { $0 += frames.map(Array.init) }
                },
                read: { [self] buffers in
                    waiting.withLock { waiting in
                        var lengths: [Int] = []
                        while !waiting.isEmpty, lengths.count < buffers.count {
                            let frame = waiting.removeFirst()
                            frame.withUnsafeBytes { buffers[lengths.count].copyMemory(from: $0) }
                            lengths.append(frame.count)
                        }
                        return lengths
                    }
                },
                onReadable: { [self] handler in self.handler.withLock { $0 = handler } })
        }

        func queue(_ frames: [[UInt8]]) {
            waiting.withLock { $0 += frames }
            handler.withLock { $0 }?()
        }
    }

    static func frame(_ index: Int, size: Int = 60) -> [UInt8] {
        [UInt8(index & 0xFF), UInt8(index >> 8)] + [UInt8](repeating: UInt8(index & 0xFF), count: size - 2)
    }

    static func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func carriesFramesBothWaysInOrder() async throws {
        let pair = try FrameSocketPair()
        let link = Link()
        pair.start(link.link)
        let guest = pair.guestEnd.fileDescriptor
        for index in 0..<200 {
            let frame = Self.frame(index)
            _ = frame.withUnsafeBytes { send(guest, $0.baseAddress, $0.count, 0) }
        }
        await Self.waitFor { link.written.withLock { $0.count } == 200 }
        #expect(link.written.withLock { $0 } == (0..<200).map { Self.frame($0) })
        link.queue((0..<20).map { Self.frame(1000 + $0) })
        var received: [[UInt8]] = []
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 2048, alignment: 1)
        defer { buffer.deallocate() }
        for _ in 0..<20 {
            let length = recv(guest, buffer.baseAddress, 2048, 0)
            received.append(Array(buffer[0..<length]))
        }
        #expect(received == (0..<20).map { Self.frame(1000 + $0) })
        pair.stop()
    }

    // A socket's buffer sizes as the kernel holds them.
    static func buffers(of descriptor: Int32) -> (send: Int, receive: Int) {
        var send: Int32 = 0
        var receive: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &send, &length)
        length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &receive, &length)
        return (Int(send), Int(receive))
    }

    @Test func setsBuffersAsVirtualizationAsks() throws {
        let pair = try FrameSocketPair()
        for descriptor in [pair.guestEnd.fileDescriptor, pair.hostDescriptor] {
            let buffers = Self.buffers(of: descriptor)
            #expect(buffers.send >= FrameSocketPair.sendBuffer)
            #expect(buffers.receive >= 2 * buffers.send)
        }
    }

    @Test func batchesUpToTheGivenMaxima() async throws {
        let pair = try FrameSocketPair()
        let guest = pair.guestEnd.fileDescriptor
        for index in 0..<150 {
            _ = Self.frame(index).withUnsafeBytes { send(guest, $0.baseAddress, $0.count, 0) }
        }
        let link = Link()
        pair.start(link.link)
        await Self.waitFor { link.written.withLock { $0.count } == 150 }
        let batches = link.batches.withLock { $0 }
        #expect(batches.allSatisfy { $0 <= FrameSocketPair.guestBatch })
        #expect(batches.contains { $0 > 1 })
        pair.stop()
    }

    @Test func handsEachBatchToTheVerdict() async throws {
        let pair = try FrameSocketPair()
        let link = Link()
        pair.start(link.link)
        _ = Self.frame(1).withUnsafeBytes { send(pair.guestEnd.fileDescriptor, $0.baseAddress, $0.count, 0) }
        await Self.waitFor { !link.batches.withLock { $0 }.isEmpty }
        #expect(link.batches.withLock { $0 } == [1])
        pair.stop()
    }

    @Test func retriesENOBUFS() async throws {
        let pair = try FrameSocketPair()
        let link = Link()
        pair.start(link.link)
        // More than the guest end's receive buffer holds, read only once all were queued.
        let count = 3000
        link.queue((0..<count).map { Self.frame($0, size: 1514) })
        let guest = pair.guestEnd.fileDescriptor
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 2048, alignment: 1)
        defer { buffer.deallocate() }
        var received = 0
        while received < count {
            let length = recv(guest, buffer.baseAddress, 2048, 0)
            guard length > 0 else { break }
            #expect(buffer[0] == UInt8(received & 0xFF))
            received += 1
        }
        #expect(received == count)
        pair.stop()
    }

    @Test func stopWaitsForThePumps() throws {
        let pair = try FrameSocketPair()
        let link = Link()
        pair.start(link.link)
        pair.stop()
        let before = link.written.withLock { $0.count }
        _ = Self.frame(1).withUnsafeBytes { send(pair.guestEnd.fileDescriptor, $0.baseAddress, $0.count, 0) }
        #expect(link.written.withLock { $0.count } == before)
        #expect(link.handler.withLock { $0 } == nil)
    }

    @Test func releasingStops() async throws {
        let link = Link()
        var pair: FrameSocketPair? = try FrameSocketPair()
        pair?.start(link.link)
        pair = nil
        await Self.waitFor { link.handler.withLock { $0 } == nil }
        #expect(link.handler.withLock { $0 } == nil)
    }
}
