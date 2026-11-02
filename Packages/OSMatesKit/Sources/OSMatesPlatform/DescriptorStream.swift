import Darwin
import Dispatch
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Every call on the descriptor runs on the stream's queue, which also closes it, so none reaches a reused number.
public final class DescriptorStream: HostStream {
    public let peer: HostPeer
    private let descriptor: Int32
    private let queue: DispatchQueue
    private let reading: Readiness
    private let writing: Readiness
    private let lifecycle: Lifecycle

    // Whether the stream closed, whether its first close asked for a reset, and how many of its two sources ended; the
    // second applies the reset and closes the descriptor.
    private final class Lifecycle: Sendable {
        let state = Mutex((closed: false, reset: false, cancelled: 0))
    }

    init(
        descriptor: Int32, peer: HostPeer,
        queue: DispatchQueue = DispatchQueue(label: "com.osmates.OSMates.forward.stream", qos: .userInitiated)
    ) {
        self.descriptor = descriptor
        self.peer = peer
        self.queue = queue
        let lifecycle = Lifecycle()
        self.lifecycle = lifecycle
        let cancelled: @Sendable () -> Void = {
            let (last, reset) = lifecycle.state.withLock { state in
                state.cancelled += 1
                return (state.cancelled == 2, state.reset)
            }
            guard last else { return }
            if reset {
                // SO_LINGER of 0 makes the close send RST.
                var linger = Darwin.linger(l_onoff: 1, l_linger: 0)
                setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
            }
            Darwin.close(descriptor)
        }
        reading = Readiness(
            DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue), cancelled: cancelled)
        writing = Readiness(
            DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue), cancelled: cancelled)
    }

    deinit {
        lifecycle.state.withLock { $0.closed = true }
        reading.cancel()
        writing.cancel()
    }

    private func onQueue<Result: Sendable>(_ body: @escaping @Sendable () -> Result) async -> Result? {
        let lifecycle = lifecycle
        return await withCheckedContinuation { continuation in
            queue.async {
                let closed = lifecycle.state.withLock { $0.closed }
                continuation.resume(returning: closed ? nil : body())
            }
        }
    }

    public func read(upTo count: Int) async throws -> Data? {
        let descriptor = descriptor
        while true {
            let attempt = await onQueue { () -> (result: Int, status: Int32, data: Data) in
                var buffer = Data(count: count)
                let result = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, count) }
                let status = result < 0 ? errno : 0
                return (result, status, result > 0 ? buffer.prefix(result) : Data())
            }
            guard let attempt else { throw POSIXError(.ECONNRESET) }
            if attempt.result > 0 { return attempt.data }
            if attempt.result == 0 { return nil }
            switch attempt.status {
            case EAGAIN, EINTR:
                guard await reading.wait() else { throw POSIXError(.ECONNRESET) }
            default:
                throw POSIXError(POSIXErrorCode(rawValue: attempt.status) ?? .EIO)
            }
        }
    }

    public func write(_ data: Data) async throws {
        let descriptor = descriptor
        var offset = 0
        while offset < data.count {
            let pending = data[(data.startIndex + offset)...]
            let attempt = await onQueue { () -> (result: Int, status: Int32) in
                let result = pending.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
                return (result, result < 0 ? errno : 0)
            }
            guard let attempt else { throw POSIXError(.ECONNRESET) }
            if attempt.result > 0 {
                offset += attempt.result
                continue
            }
            switch attempt.status {
            case EAGAIN, EINTR:
                guard await writing.wait() else { throw POSIXError(.ECONNRESET) }
            default:
                throw POSIXError(POSIXErrorCode(rawValue: attempt.status) ?? .EIO)
            }
        }
    }

    public func finishWriting() async {
        let descriptor = descriptor
        _ = await onQueue { Darwin.shutdown(descriptor, SHUT_WR) }
    }

    // The first close decides. Its reset is kept under the lock, so a stream released at once still resets.
    public func close(reset: Bool) {
        let first = lifecycle.state.withLock { state in
            guard !state.closed else { return false }
            state.closed = true
            state.reset = reset
            return true
        }
        guard first else { return }
        reading.cancel()
        writing.cancel()
    }

    // A source that is resumed only while someone waits, so that a socket nobody reads does not keep firing.
    final class Readiness: Sendable {
        private struct State {
            // Dispatch sources are not Sendable; this one is used under the lock only.
            var source: any DispatchSourceProtocol
            var armed = false
            var cancelled = false
            var waiter: CheckedContinuation<Bool, Never>?
        }

        private let state: Mutex<State>

        init(_ source: sending any DispatchSourceProtocol, cancelled: @escaping @Sendable () -> Void) {
            state = Mutex(State(source: source))
            state.withLock { state in
                state.source.setEventHandler { [weak self] in self?.fired() }
                state.source.setCancelHandler(handler: cancelled)
                state.source.activate()
                state.source.suspend()
            }
        }

        // False once the stream closed.
        func wait() async -> Bool {
            await withCheckedContinuation { continuation in
                let refused = state.withLock { state -> Bool in
                    guard !state.cancelled else { return true }
                    state.waiter = continuation
                    if !state.armed {
                        state.armed = true
                        state.source.resume()
                    }
                    return false
                }
                if refused { continuation.resume(returning: false) }
            }
        }

        private func fired() {
            let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
                if state.armed, !state.cancelled {
                    state.armed = false
                    state.source.suspend()
                }
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: true)
        }

        // A suspended source would never run its cancel handler, so it is resumed first.
        func cancel() {
            let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
                guard !state.cancelled else { return nil }
                state.cancelled = true
                if !state.armed {
                    state.armed = true
                    state.source.resume()
                }
                state.source.cancel()
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: false)
        }
    }
}

public enum SocketPairs {
    public static func make() throws -> (local: any HostStream, remote: FileHandle) {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError.current }
        for descriptor in descriptors {
            Sockets.configure(descriptor)
        }
        Sockets.setNonBlocking(descriptors[0])
        return (
            DescriptorStream(descriptor: descriptors[0], peer: .local),
            FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        )
    }
}

extension [CChar] {
    var cString: String {
        String(decoding: prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

extension POSIXError {
    static var current: POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

// A listener's read sources, which are not Sendable, behind a lock. Each closes its descriptor in its cancel handler,
// once Dispatch no longer uses it.
final class SourceSet: Sendable {
    private let sources: Mutex<[any DispatchSourceProtocol]>
    private let closed: DispatchGroup
    // A handler's pass reads at most this many: the source fires again while more wait, and a cancel, which waits for
    // the pass under way, takes effect between passes however fast they come.
    static let perPass = 64

    init(reading descriptors: [Int32], on queue: DispatchQueue, handler: (Int32) -> @Sendable () -> Void) {
        let closed = DispatchGroup()
        var sources: [any DispatchSourceProtocol] = []
        for descriptor in descriptors {
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler(handler: handler(descriptor))
            closed.enter()
            source.setCancelHandler {
                Darwin.close(descriptor)
                closed.leave()
            }
            source.activate()
            sources.append(source)
        }
        self.sources = Mutex(sources)
        self.closed = closed
    }

    // Returns once every descriptor is closed (ADR-0084). It blocks no thread, so a caller on the sources' queue cannot
    // hold up the cancel handlers it waits for.
    func cancelAndClose() async {
        cancel()
        await withCheckedContinuation { continuation in
            closed.notify(queue: .global(qos: .userInitiated)) { continuation.resume() }
        }
    }

    func cancel() {
        sources.withLock { sources in
            for source in sources where !source.isCancelled {
                source.cancel()
            }
        }
    }

    func isCancelled(_ index: Int) -> Bool {
        sources.withLock { $0[index].isCancelled }
    }
}

enum Sockets {
    // Close-on-exec, and no SIGPIPE, which would end the worker with its machine.
    static func configure(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setNonBlocking(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
    }

    static func set(_ descriptor: Int32, _ level: Int32, _ name: Int32, _ value: Int32) -> Bool {
        var value = value
        return setsockopt(descriptor, level, name, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    static func peer(of storage: sockaddr_storage) -> HostPeer? {
        var storage = storage
        switch Int32(storage.ss_family) {
        case AF_INET:
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { address in
                    HostPeer(
                        address: .ipv4(IPv4Address(UInt32(bigEndian: address.pointee.sin_addr.s_addr))),
                        port: UInt16(bigEndian: address.pointee.sin_port))
                }
            }
        case AF_INET6:
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { address in
                    IPv6Address(bytes: withUnsafeBytes(of: address.pointee.sin6_addr) { Array($0) }).map {
                        HostPeer(address: .ipv6($0), port: UInt16(bigEndian: address.pointee.sin6_port))
                    }
                }
            }
        default:
            return nil
        }
    }
}
