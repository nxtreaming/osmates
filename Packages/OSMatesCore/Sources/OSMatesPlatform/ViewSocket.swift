import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A view's socket: whole view messages by their 5-byte header, a length past the view's cap ending it, and writes that
// never wait. It stops reading while `limit` bytes wait for the reader, so the writer waits instead (ADR-0174).
public final class ViewSocket: ViewChannel, Sendable {
    // A frame at the cap and a few small messages behind it.
    public static let defaultLimit = ViewMessage.headerSize + ViewMessage.maximumPayload + 64 * 1024

    public let messages: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    // Its own duplicate of the handed descriptor, closed once both sources are cancelled, as Dispatch requires.
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "com.osmates.view-socket")
    private let sources: Sources

    // The read and write sources and what waits on them, shared with the stream's reader before `self` exists.
    private final class Sources: Sendable {
        struct State {
            var buffer = Data()
            var reader: DispatchSourceRead?
            var readerSuspended = false
            var queued = 0
            var writer: DispatchSourceWrite?
            var writerResumed = false
            var writable: [@Sendable () -> Void] = []
            var closed = false
            // Reads what came while the source waited: it tells of data that arrives, not of data already there.
            var readAgain: (@Sendable () -> Void)?
        }

        let state = Mutex(State())
        let limit: Int

        init(limit: Int) {
            self.limit = limit
        }

        func taken(_ count: Int) {
            let readAgain = state.withLock { state -> (@Sendable () -> Void)? in
                state.queued -= count
                guard state.readerSuspended, state.queued < limit, !state.closed, let reader = state.reader else {
                    return nil
                }
                state.readerSuspended = false
                reader.resume()
                return state.readAgain
            }
            readAgain?()
        }

        // False when the reader took messages meanwhile.
        func pause() -> Bool {
            state.withLock { state in
                guard let reader = state.reader, !state.readerSuspended, state.queued >= limit else { return false }
                state.readerSuspended = true
                reader.suspend()
                return true
            }
        }

        var isFull: Bool { state.withLock { $0.queued >= limit } }
    }

    private final class Iterator: @unchecked Sendable {
        // Called by the one task that reads `messages`.
        private var iterator: AsyncStream<Data>.AsyncIterator

        init(_ stream: AsyncStream<Data>) {
            iterator = stream.makeAsyncIterator()
        }

        func next() async -> Data? {
            await iterator.next()
        }
    }

    public init(_ handle: FileHandle, limit: Int = ViewSocket.defaultLimit) {
        let descriptor = dup(handle.fileDescriptor)
        try? handle.close()
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        self.descriptor = descriptor
        let sources = Sources(limit: limit)
        self.sources = sources
        let (queued, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        self.continuation = continuation
        let iterator = Iterator(queued)
        messages = AsyncStream(unfolding: {
            guard let message = await iterator.next() else { return nil }
            sources.taken(message.count)
            return message
        })
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        let writer = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        reader.setEventHandler { [weak self] in self?.read() }
        writer.setEventHandler { [weak self] in self?.roomCame() }
        let cancelled = Mutex(0)
        let closeAfterBoth: @Sendable () -> Void = {
            let last = cancelled.withLock { count in
                count += 1
                return count == 2
            }
            if last {
                Darwin.close(descriptor)
            }
        }
        reader.setCancelHandler(handler: closeAfterBoth)
        writer.setCancelHandler(handler: closeAfterBoth)
        let queue = queue
        sources.state.withLock { state in
            state.reader = reader
            state.writer = writer
            state.readAgain = { [weak self] in
                guard let self else { return }
                queue.async { self.read() }
            }
        }
        reader.resume()
    }

    deinit {
        close()
    }

    private func read() {
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            if sources.isFull {
                if sources.pause() { return }
                continue
            }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                let ready = sources.state.withLock { state -> [Data]? in
                    state.buffer.append(contentsOf: chunk.prefix(count))
                    var ready: [Data] = []
                    while state.buffer.count >= ViewMessage.headerSize {
                        let start = state.buffer.startIndex
                        let length = state.buffer[start + 1..<start + 5].reduce(0) { $0 << 8 | Int($1) }
                        guard length <= ViewMessage.maximumPayload else { return nil }
                        let whole = ViewMessage.headerSize + length
                        guard state.buffer.count >= whole else { break }
                        ready.append(Data(state.buffer[start..<start + whole]))
                        state.buffer = Data(state.buffer[(start + whole)...])
                        state.queued += whole
                    }
                    return ready
                }
                guard let ready else {
                    close()
                    return
                }
                for message in ready {
                    continuation.yield(message)
                }
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN {
                return
            } else {
                close()
                return
            }
        }
    }

    public func write(_ bytes: Data) -> Int? {
        guard !sources.state.withLock({ $0.closed }) else { return nil }
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { buffer in
                Darwin.write(descriptor, buffer.baseAddress?.advanced(by: offset), buffer.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN {
                return offset
            } else {
                return offset > 0 ? offset : nil
            }
        }
        return offset
    }

    public func whenWritable(_ handler: @escaping @Sendable () -> Void) {
        let added = sources.state.withLock { state -> Bool in
            guard !state.closed, let writer = state.writer else { return false }
            state.writable.append(handler)
            if !state.writerResumed {
                state.writerResumed = true
                writer.resume()
            }
            return true
        }
        if !added {
            queue.async(execute: handler)
        }
    }

    private func roomCame() {
        let handlers = sources.state.withLock { state -> [@Sendable () -> Void] in
            if state.writerResumed, let writer = state.writer {
                state.writerResumed = false
                writer.suspend()
            }
            defer { state.writable = [] }
            return state.writable
        }
        for handler in handlers {
            handler()
        }
    }

    public func close() {
        let ended = sources.state.withLock {
            state -> (DispatchSourceRead?, DispatchSourceWrite?, [@Sendable () -> Void])? in
            guard !state.closed else { return nil }
            state.closed = true
            // A suspended source is resumed before it is cancelled, as Dispatch requires.
            if state.readerSuspended {
                state.reader?.resume()
            }
            if !state.writerResumed {
                state.writer?.resume()
            }
            defer {
                state.reader = nil
                state.writer = nil
                state.readAgain = nil
                state.writable = []
            }
            return (state.reader, state.writer, state.writable)
        }
        guard let (reader, writer, waiting) = ended else { return }
        shutdown(descriptor, SHUT_RDWR)
        reader?.cancel()
        writer?.cancel()
        continuation.finish()
        // A writer that waited for room finds the socket closed.
        for handler in waiting {
            queue.async(execute: handler)
        }
    }
}

extension SocketPairs {
    // A view's pair: this end read and written as view messages, the other handed on (ADR-0174).
    public static func views() throws -> (local: any ViewChannel, remote: FileHandle) {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError.current }
        for descriptor in descriptors {
            Sockets.configure(descriptor)
        }
        return (
            ViewSocket(FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)),
            FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        )
    }
}
