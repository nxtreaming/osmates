import Darwin
import Foundation
import Synchronization

// The datagram socket pair a Virtualization.framework machine's file-handle attachment sends its frames on, and the
// pumps that move them between the other end and a link of closures, the worker's filter port (ADR-0086 decision 1).
// SO_SNDBUF 1 MiB and SO_RCVBUF 4 MiB on both ends, as VZFileHandleNetworkDeviceAttachment asks. One thread a direction:
// the API gives one socket a device, and splitting it across threads would reorder frames.
public final class FrameSocketPair: @unchecked Sendable {
    public static let sendBuffer = 1 << 20
    public static let receiveBuffer = 4 << 20
    public static let guestBatch = 64

    public struct Link: Sendable {
        public var maximumFrameSize: Int
        // At most `readLimit` frames a read.
        public var readLimit: Int
        public var write: @Sendable ([UnsafeRawBufferPointer]) -> Void
        public var read: @Sendable ([UnsafeMutableRawBufferPointer]) -> [Int]
        public var onReadable: @Sendable ((@Sendable () -> Void)?) -> Void

        public init(
            maximumFrameSize: Int, readLimit: Int = 256, write: @escaping @Sendable ([UnsafeRawBufferPointer]) -> Void,
            read: @escaping @Sendable ([UnsafeMutableRawBufferPointer]) -> [Int],
            onReadable: @escaping @Sendable ((@Sendable () -> Void)?) -> Void
        ) {
            self.maximumFrameSize = maximumFrameSize
            self.readLimit = readLimit
            self.write = write
            self.read = read
            self.onReadable = onReadable
        }
    }

    // The guest's end, for the attachment; the pair owns the descriptor.
    public let guestEnd: FileHandle
    // The pumps hold this, never the pair, so that releasing the pair stops them.
    private let pumps: Pumps

    public init(retryInterval: Duration = .microseconds(200)) throws(POSIXError) {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &descriptors) == 0 else { throw POSIXError.current }
        for descriptor in descriptors {
            var send = Int32(Self.sendBuffer)
            var receive = Int32(Self.receiveBuffer)
            guard setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &send, socklen_t(MemoryLayout<Int32>.size)) == 0,
                setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &receive, socklen_t(MemoryLayout<Int32>.size)) == 0
            else {
                let error = POSIXError.current
                for open in descriptors { close(open) }
                throw error
            }
        }
        guestEnd = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        pumps = Pumps(hostEnd: descriptors[1], retryInterval: useconds_t(max(1, retryInterval / .microseconds(1))))
    }

    deinit {
        pumps.stop()
    }

    var hostDescriptor: Int32 { pumps.hostEnd }

    // The pumps run until `stop`, or until the pair is released.
    public func start(_ link: Link) {
        pumps.start(link)
    }

    // Returns once both pumps ended.
    public func stop() {
        pumps.stop()
    }
}

private final class Pumps: @unchecked Sendable {
    let hostEnd: Int32
    private let retryInterval: useconds_t
    private let state = Mutex(State())
    private let wake = DispatchSemaphore(value: 0)
    private let ended = DispatchGroup()

    private struct State {
        var started = false
        var stopping = false
        var closed = false
    }

    init(hostEnd: Int32, retryInterval: useconds_t) {
        self.hostEnd = hostEnd
        self.retryInterval = retryInterval
    }

    deinit {
        close(hostEnd)
    }

    func start(_ link: FrameSocketPair.Link) {
        let already = state.withLock { state -> Bool in
            defer { state.started = true }
            return state.started || state.stopping
        }
        guard !already else { return }
        ended.enter()
        Thread.detachNewThread { [self] in
            Thread.current.qualityOfService = .userInitiated
            pumpFromGuest(link)
            ended.leave()
        }
        ended.enter()
        Thread.detachNewThread { [self] in
            Thread.current.qualityOfService = .userInitiated
            pumpToGuest(link)
            ended.leave()
        }
        link.onReadable { [wake] in wake.signal() }
    }

    func stop() {
        let started = state.withLock { state -> Bool in
            let started = state.started && !state.stopping
            state.stopping = true
            return started
        }
        guard started else { return }
        shutdown(hostEnd, SHUT_RDWR)
        wake.signal()
        ended.wait()
    }

    private var isStopping: Bool {
        state.withLock { $0.stopping }
    }

    // Up to 64 datagrams at once: a blocking receive for the first, then what waits, without blocking.
    private func pumpFromGuest(_ link: FrameSocketPair.Link) {
        let size = 65536
        let storage = UnsafeMutableRawBufferPointer.allocate(
            byteCount: size * FrameSocketPair.guestBatch, alignment: 16)
        defer { storage.deallocate() }
        var frames: [UnsafeRawBufferPointer] = []
        frames.reserveCapacity(FrameSocketPair.guestBatch)
        while !isStopping {
            frames.removeAll(keepingCapacity: true)
            for index in 0..<FrameSocketPair.guestBatch {
                let buffer = UnsafeMutableRawBufferPointer(rebasing: storage[(index * size)..<((index + 1) * size)])
                let received = recv(hostEnd, buffer.baseAddress, size, index == 0 ? 0 : MSG_DONTWAIT)
                if received > 0 {
                    frames.append(UnsafeRawBufferPointer(rebasing: buffer[0..<received]))
                    continue
                }
                if received == 0 || (received < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    if !frames.isEmpty { link.write(frames) }
                    return
                }
                break
            }
            if !frames.isEmpty { link.write(frames) }
        }
    }

    // On each wake, the link's frames until none wait, a send each; ENOBUFS waits a moment and tries again.
    private func pumpToGuest(_ link: FrameSocketPair.Link) {
        let size = max(link.maximumFrameSize, 1)
        let count = max(link.readLimit, 1)
        let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: size * count, alignment: 16)
        defer { storage.deallocate() }
        let buffers = (0..<count).map {
            UnsafeMutableRawBufferPointer(rebasing: storage[($0 * size)..<(($0 + 1) * size)])
        }
        while !isStopping {
            let lengths = link.read(buffers)
            guard !lengths.isEmpty else {
                wake.wait()
                continue
            }
            for (index, length) in lengths.enumerated() where length > 0 {
                while !isStopping {
                    let sent = send(hostEnd, buffers[index].baseAddress, length, 0)
                    if sent >= 0 { break }
                    guard errno == ENOBUFS || errno == EAGAIN || errno == EINTR else { return }
                    usleep(retryInterval)
                }
            }
        }
        link.onReadable(nil)
    }
}
