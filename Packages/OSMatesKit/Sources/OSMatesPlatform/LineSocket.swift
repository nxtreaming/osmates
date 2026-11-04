import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import Synchronization

// Stops reading while `limit` bytes wait for the reader, so the writer waits instead (ADR-0151 point 5).
public final class LineSocket: Sendable {
    public let lines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let handle: FileHandle
    private let limit: Int
    private let queue = DispatchQueue(label: "com.osmates.line-socket")
    private let reading: Reading

    // The read source, the line not yet whole, and the bytes of lines the reader hasn't taken.
    private final class Reading: Sendable {
        struct State {
            var buffer = Data()
            var source: DispatchSourceRead?
            var suspended = false
            var queued = 0
            var closed = false
            // Reads what came while the source waited: it tells of data that arrives, not of data already there.
            var readAgain: (@Sendable () -> Void)?
        }

        let state = Mutex(State())
        let limit: Int

        init(limit: Int) {
            self.limit = limit
        }

        var isFull: Bool { state.withLock { $0.queued >= limit } }

        // The source waits until the reader takes lines; false when the reader took them meanwhile.
        func pause() -> Bool {
            state.withLock { state in
                guard let source = state.source, !state.suspended, state.queued >= limit else { return false }
                state.suspended = true
                source.suspend()
                return true
            }
        }

        func taken(_ count: Int) {
            let readAgain = state.withLock { state -> (@Sendable () -> Void)? in
                state.queued -= count
                guard state.suspended, state.queued < limit, let source = state.source else { return nil }
                state.suspended = false
                source.resume()
                return state.readAgain
            }
            readAgain?()
        }

        // A suspended source is resumed before it is cancelled, as Dispatch requires.
        func cancel() {
            state.withLock { state in
                guard let source = state.source else { return }
                if state.suspended {
                    state.suspended = false
                    source.resume()
                }
                source.cancel()
                state.source = nil
            }
        }
    }

    // The stream's iterator, which the reading task alone calls.
    private final class LineIterator: @unchecked Sendable {
        private var iterator: AsyncStream<Data>.AsyncIterator

        init(_ stream: AsyncStream<Data>) {
            iterator = stream.makeAsyncIterator()
        }

        func next() async -> Data? {
            await iterator.next()
        }
    }

    public init(_ handle: FileHandle, limit: Int) {
        self.handle = handle
        self.limit = limit
        let reading = Reading(limit: limit)
        self.reading = reading
        let (queued, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        self.continuation = continuation
        let iterator = LineIterator(queued)
        lines = AsyncStream(unfolding: {
            guard let line = await iterator.next() else { return nil }
            reading.taken(line.count)
            return line
        })
        let descriptor = handle.fileDescriptor
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        let queue = queue
        reading.state.withLock { state in
            state.source = source
            state.readAgain = { [weak self] in
                guard let self else { return }
                queue.async { self.read() }
            }
        }
        source.resume()
    }

    deinit {
        reading.cancel()
    }

    private func read() {
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            if reading.isFull {
                if reading.pause() { return }
                continue
            }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                let ready = reading.state.withLock { state -> [Data]? in
                    state.buffer.append(contentsOf: chunk.prefix(count))
                    var ready: [Data] = []
                    while let newline = state.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                        let line = Data(state.buffer[state.buffer.startIndex..<newline])
                        state.buffer = Data(state.buffer[state.buffer.index(after: newline)...])
                        if !line.isEmpty {
                            ready.append(line)
                            state.queued += line.count
                        }
                    }
                    return state.buffer.count > limit ? nil : ready
                }
                guard let ready else {
                    end()
                    return
                }
                for line in ready {
                    continuation.yield(line)
                }
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN {
                return
            } else {
                end()
                return
            }
        }
    }

    private func end() {
        reading.cancel()
        continuation.finish()
    }

    // In order, off the caller's thread, which a full socket would hold.
    @discardableResult
    public func send(_ line: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            writing.async { continuation.resume(returning: self.write(line)) }
        }
    }

    private let writing = DispatchQueue(label: "com.osmates.line-socket.write")

    // Writes the line and its newline whole, waiting while the socket is full; false once the other end went.
    @discardableResult
    public func write(_ line: Data) -> Bool {
        guard !reading.state.withLock({ $0.closed }) else { return false }
        var bytes = [UInt8](line)
        bytes.append(UInt8(ascii: "\n"))
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes {
                Darwin.write(handle.fileDescriptor, $0.baseAddress, $0.count)
            }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN {
                guard !reading.state.withLock({ $0.closed }) else { return false }
                var poller = pollfd(fd: handle.fileDescriptor, events: Int16(POLLOUT), revents: 0)
                _ = poll(&poller, 1, 1000)
            } else {
                return false
            }
        }
        return true
    }

    // The other end reads what was written, then the end of it.
    public func finishWriting() {
        shutdown(handle.fileDescriptor, SHUT_WR)
    }

    public func close() {
        let already = reading.state.withLock { state in
            defer { state.closed = true }
            return state.closed
        }
        guard !already else { return }
        shutdown(handle.fileDescriptor, SHUT_RDWR)
        end()
    }
}

extension LineSocket: LineChannel {}
