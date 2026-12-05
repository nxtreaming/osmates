import Darwin
import Dispatch
import Foundation
import Synchronization

// Each wait is on a dispatch source, never a blocked thread, so the pool stays free for the code under test.
public final class LoopbackPeer: Sendable {
    public enum Family: Sendable {
        case ipv4, ipv6
    }

    public enum Address: Sendable {
        case loopback, any
    }

    // As SO_RCVTIMEO bounded the blocking reads this replaces.
    public static let limit = Duration.seconds(5)

    public let family: Family
    public let address: Address
    private let owned: Bool
    private let state: Mutex<State>

    private struct State {
        var descriptor: Int32
        var waits: [ObjectIdentifier: DescriptorWait] = [:]
        var closing = false
    }

    public convenience init(_ family: Family = .ipv4, _ type: Int32 = SOCK_STREAM, address: Address = .loopback) throws
    {
        let descriptor = Darwin.socket(family == .ipv4 ? AF_INET : AF_INET6, type, 0)
        guard descriptor >= 0 else { throw Self.error(errno) }
        if family == .ipv6 {
            var on: Int32 = 1
            setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        self.init(adopting: descriptor, family: family, address: address)
    }

    // A descriptor another object owns and closes, such as the guest's end of a socket pair under test.
    public convenience init(borrowing descriptor: Int32) {
        self.init(descriptor: descriptor, family: .ipv4, address: .loopback, owned: false)
    }

    private convenience init(adopting descriptor: Int32, family: Family, address: Address) {
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        self.init(descriptor: descriptor, family: family, address: address, owned: true)
    }

    private init(descriptor: Int32, family: Family, address: Address, owned: Bool) {
        self.family = family
        self.address = address
        self.owned = owned
        state = Mutex(State(descriptor: descriptor))
    }

    deinit {
        let descriptor = state.withLock { $0.descriptor }
        if owned, descriptor >= 0 {
            Darwin.close(descriptor)
        }
    }

    public static func connected(to port: some BinaryInteger, from local: UInt16? = nil) async throws -> LoopbackPeer {
        let peer = try LoopbackPeer()
        if let local {
            peer.reuseAddress()
            try peer.bind(local)
        }
        try await peer.connect(UInt16(port))
        return peer
    }

    public static func listening() throws -> LoopbackPeer {
        let peer = try LoopbackPeer()
        try peer.bind(0)
        try peer.listen()
        return peer
    }

    public var descriptor: Int32 {
        state.withLock { $0.descriptor }
    }

    public var port: UInt16 {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return withUnsafePointer(to: &storage) { pointer in
            if Int32(pointer.pointee.ss_family) == AF_INET6 {
                pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin6_port)
                }
            } else {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
            }
        }
    }

    public func reuseAddress() {
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    public func setSendBuffer(_ size: Int32) {
        var size = size
        setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    public func bind(_ port: UInt16) throws {
        let (bound, code) = withAddress(port) { (Darwin.bind(descriptor, $0, $1), errno) }
        guard bound == 0 else { throw Self.error(code) }
    }

    public func listen() throws {
        guard Darwin.listen(descriptor, 16) == 0 else { throw Self.error(errno) }
    }

    public func connect(_ port: UInt16, within limit: Duration = LoopbackPeer.limit) async throws {
        let (connected, code) = withAddress(port) { (Darwin.connect(descriptor, $0, $1), errno) }
        if connected == 0 { return }
        guard code == EINPROGRESS || code == EINTR else { throw Self.error(code) }
        guard try await wait(.write, until: .now + limit) else { throw POSIXError(.ETIMEDOUT) }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &length)
        guard failure == 0 else { throw Self.error(failure) }
    }

    public func accept(within limit: Duration = LoopbackPeer.limit) async throws -> LoopbackPeer {
        let deadline = ContinuousClock.now + limit
        while true {
            let (accepted, code) = (Darwin.accept(descriptor, nil, nil), errno)
            if accepted >= 0 {
                return LoopbackPeer(adopting: accepted, family: family, address: address)
            }
            guard code == EAGAIN || code == EINTR || code == ECONNABORTED else { throw Self.error(code) }
            guard try await wait(.read, until: deadline) else { throw POSIXError(.ETIMEDOUT) }
        }
    }

    // Hands the descriptor over to the caller, who closes it.
    public func detach() -> Int32 {
        state.withLock { state in
            defer { state.descriptor = -1 }
            return state.descriptor
        }
    }

    public func write(_ data: Data, within limit: Duration = LoopbackPeer.limit) async throws {
        let deadline = ContinuousClock.now + limit
        var offset = 0
        while offset < data.count {
            let (sent, code) = data.withUnsafeBytes { bytes in
                let rest = UnsafeRawBufferPointer(rebasing: bytes[offset...])
                return (Darwin.send(descriptor, rest.baseAddress, rest.count, MSG_DONTWAIT), errno)
            }
            if sent >= 0 {
                offset += sent
                continue
            }
            guard code == EAGAIN || code == EINTR else { throw Self.error(code) }
            guard try await wait(.write, until: deadline) else { throw POSIXError(.ETIMEDOUT) }
        }
    }

    public func send(_ text: String, within limit: Duration = LoopbackPeer.limit) async throws {
        try await write(Data(text.utf8), within: limit)
    }

    public func send(_ data: Data, to port: UInt16, within limit: Duration = LoopbackPeer.limit) async throws {
        let deadline = ContinuousClock.now + limit
        while true {
            let (sent, code) = withAddress(port) { address, length in
                data.withUnsafeBytes {
                    (sendto(descriptor, $0.baseAddress, $0.count, MSG_DONTWAIT, address, length), errno)
                }
            }
            if sent == data.count { return }
            guard sent < 0, code == EAGAIN || code == EINTR else { throw Self.error(sent < 0 ? code : EMSGSIZE) }
            guard try await wait(.write, until: deadline) else { throw POSIXError(.ETIMEDOUT) }
        }
    }

    public func shutdownWrite() {
        Darwin.shutdown(descriptor, SHUT_WR)
    }

    // One read: the bytes that came, or none at the end; ETIMEDOUT once `limit` passed with nothing to read.
    public func read(upTo count: Int = 65_536, within limit: Duration = LoopbackPeer.limit) async throws -> Data {
        let deadline = ContinuousClock.now + limit
        var buffer = [UInt8](repeating: 0, count: count)
        while true {
            let (read, code) = buffer.withUnsafeMutableBytes {
                (Darwin.recv(descriptor, $0.baseAddress, $0.count, MSG_DONTWAIT), errno)
            }
            if read >= 0 { return Data(buffer.prefix(read)) }
            guard code == EAGAIN || code == EINTR else { throw Self.error(code) }
            guard try await wait(.read, until: deadline) else { throw POSIXError(.ETIMEDOUT) }
        }
    }

    // What came until the other end closed, and whether it closed before a read failed or waited past `limit`.
    public func readUntilClosed(within limit: Duration = LoopbackPeer.limit) async -> (text: String, closed: Bool) {
        let (data, closed) = await drain(within: limit)
        return (String(decoding: data, as: UTF8.self), closed)
    }

    // The bytes until the end, a failed read or one that waited past `limit`.
    public func readAll(within limit: Duration = LoopbackPeer.limit) async -> Data {
        await drain(within: limit).data
    }

    // The error reads end with: 0 at the end, EAGAIN once one waited past `limit`.
    public func readError(within limit: Duration = LoopbackPeer.limit) async -> Int32 {
        while true {
            do {
                if try await read(upTo: 16, within: limit).isEmpty { return 0 }
            } catch let error as POSIXError {
                return error.code == .ETIMEDOUT ? EAGAIN : error.code.rawValue
            } catch {
                return ECANCELED
            }
        }
    }

    private func drain(within limit: Duration) async -> (data: Data, closed: Bool) {
        var received = Data()
        while true {
            guard let chunk = try? await read(upTo: 4096, within: limit) else { return (received, false) }
            guard !chunk.isEmpty else { return (received, true) }
            received.append(chunk)
        }
    }

    // Closes an owned descriptor at once, or once the waits on it ended.
    public func close() {
        let (descriptor, waits) = state.withLock { state -> (Int32?, [DescriptorWait]) in
            guard owned, state.descriptor >= 0, !state.closing else { return (nil, []) }
            guard state.waits.isEmpty else {
                state.closing = true
                return (nil, Array(state.waits.values))
            }
            defer { state.descriptor = -1 }
            return (state.descriptor, [])
        }
        if let descriptor {
            Darwin.close(descriptor)
        }
        for wait in waits {
            wait.end(.closed)
        }
    }

    private func wait(_ kind: DescriptorWait.Kind, until deadline: ContinuousClock.Instant) async throws -> Bool {
        let remaining = deadline - .now
        guard remaining > .zero else { return false }
        let wait = state.withLock { state -> DescriptorWait? in
            guard state.descriptor >= 0, !state.closing else { return nil }
            let wait = DescriptorWait(kind, descriptor: state.descriptor)
            state.waits[ObjectIdentifier(wait)] = wait
            return wait
        }
        guard let wait else { throw POSIXError(.EBADF) }
        let outcome = await wait.outcome(within: remaining)
        let closing = state.withLock { state -> Int32? in
            state.waits[ObjectIdentifier(wait)] = nil
            guard state.closing, state.waits.isEmpty, state.descriptor >= 0 else { return nil }
            defer { state.descriptor = -1 }
            return state.descriptor
        }
        if let closing {
            Darwin.close(closing)
        }
        switch outcome {
        case .ready: return true
        case .late: return false
        case .cancelled: throw CancellationError()
        case .closed: throw POSIXError(.EBADF)
        }
    }

    private func withAddress<Result>(_ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        switch family {
        case .ipv4:
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            if self.address == .loopback {
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
            }
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case .ipv6:
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            if self.address == .loopback {
                address.sin6_addr = in6addr_loopback
            }
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
    }

    private static func error(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

// Returns only once its source is cancelled, so the descriptor may close right after.
private final class DescriptorWait: Sendable {
    enum Kind {
        case read, write
    }

    enum Outcome: Sendable {
        case ready, late, cancelled, closed
    }

    private static let queue = DispatchQueue(label: "com.osmates.tests.loopback-peer")

    private struct State {
        let source: any DispatchSourceProtocol
        var outcome: Outcome?
        var started = false
        var continuation: CheckedContinuation<Outcome, Never>?
    }

    private let state: Mutex<State>

    init(_ kind: Kind, descriptor: Int32) {
        let source: any DispatchSourceProtocol =
            switch kind {
            case .read: DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: Self.queue)
            case .write: DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: Self.queue)
            }
        state = Mutex(State(source: source))
    }

    func outcome(within limit: Duration) async -> Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                start(continuation, limit: limit)
            }
        } onCancel: {
            end(.cancelled)
        }
    }

    // The first outcome wins; the source is cancelled once it has also started.
    func end(_ outcome: Outcome) {
        state.withLock { state in
            guard state.outcome == nil else { return }
            state.outcome = outcome
            if state.started {
                state.source.cancel()
            }
        }
    }

    private func start(_ continuation: CheckedContinuation<Outcome, Never>, limit: Duration) {
        state.withLock { state in
            state.source.setEventHandler { [self] in end(.ready) }
            state.source.setCancelHandler { [self] in finish() }
            state.source.activate()
            state.continuation = continuation
            state.started = true
            if state.outcome != nil {
                state.source.cancel()
            }
        }
        Self.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(limit / .nanoseconds(1)))) { [self] in end(.late) }
    }

    private func finish() {
        let (continuation, outcome) = state.withLock { state in
            defer { state.continuation = nil }
            return (state.continuation, state.outcome ?? .closed)
        }
        continuation?.resume(returning: outcome)
    }
}
