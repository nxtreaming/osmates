import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A test connects or sends from any peer, on the Mac's loopback or not.
public final class FakeLoopbackListening: LoopbackListening {
    public struct Listen: Hashable, Sendable {
        public var port: UInt16
        public var transport: ForwardTransport
        public var probing: Bool
    }

    private struct State {
        var listens: [Listen] = []
        var refusals: [UInt16: LoopbackListenError] = [:]
        var streams: [UInt16: FakeStreamListener] = [:]
        var datagrams: [UInt16: FakeDatagramListener] = [:]
    }

    private let state = Mutex(State())
    private let closing = FakeGate()

    public init() {}

    public var listens: [Listen] {
        state.withLock { $0.listens }
    }

    // Stops close their sockets only once `releaseStops()` lets them, as a close that takes its time.
    public func holdStops() {
        closing.hold()
    }

    public func releaseStops() {
        closing.release()
    }

    public var heldStops: Int {
        closing.waiting
    }

    // Listens on the port fail with `error` until it is nil again.
    public func refuse(_ port: UInt16, with error: LoopbackListenError?) {
        state.withLock { $0.refusals[port] = error }
    }

    public func isListening(_ port: UInt16, _ transport: ForwardTransport = .tcp) -> Bool {
        state.withLock { state in
            switch transport {
            case .tcp: state.streams[port].map { !$0.isStopped } ?? false
            case .udp: state.datagrams[port].map { !$0.isStopped } ?? false
            }
        }
    }

    public func listenForStreams(on port: UInt16, probing: Bool) async throws(LoopbackListenError)
        -> any StreamListener
    {
        let listener = FakeStreamListener(closing: closing)
        try state.withLock { state throws(LoopbackListenError) in
            state.listens.append(Listen(port: port, transport: .tcp, probing: probing))
            if let refusal = state.refusals[port] { throw refusal }
            state.streams[port] = listener
        }
        return listener
    }

    public func listenForDatagrams(on port: UInt16) async throws(LoopbackListenError) -> any DatagramListener {
        let listener = FakeDatagramListener(closing: closing)
        try state.withLock { state throws(LoopbackListenError) in
            state.listens.append(Listen(port: port, transport: .udp, probing: false))
            if let refusal = state.refusals[port] { throw refusal }
            state.datagrams[port] = listener
        }
        return listener
    }

    // A connection to the port's listener from `peer`, or nil when nothing listens there.
    public func connect(
        to port: UInt16, from peer: HostPeer = HostPeer(address: .ipv4(IPv4Address(0x7F00_0001)), port: 50_000)
    )
        -> FakeClient?
    {
        guard let listener = state.withLock({ $0.streams[port] }), !listener.isStopped else { return nil }
        let connection = FakeConnection()
        listener.accept(FakeHostStream(connection: connection, peer: peer))
        return FakeClient(connection: connection)
    }

    // False when nothing listens on the port.
    @discardableResult
    public func send(_ data: Data, to port: UInt16, from peer: HostPeer) -> Bool {
        guard let listener = state.withLock({ $0.datagrams[port] }), !listener.isStopped else { return false }
        listener.receive(HostDatagram(data: data, peer: peer))
        return true
    }

    // What the forward sent back to the peer, oldest first.
    public func replies(on port: UInt16, to peer: HostPeer) -> [Data] {
        state.withLock { $0.datagrams[port] }?.replies(to: peer) ?? []
    }
}

final class FakeStreamListener: StreamListener {
    let connections: AsyncStream<any HostStream>
    private let continuation: AsyncStream<any HostStream>.Continuation
    private let closing: FakeGate
    private let stopped = Mutex(false)

    init(closing: FakeGate) {
        (connections, continuation) = AsyncStream.makeStream()
        self.closing = closing
    }

    var isStopped: Bool { stopped.withLock { $0 } }

    func accept(_ stream: any HostStream) {
        continuation.yield(stream)
    }

    func stop() async {
        continuation.finish()
        await closing.pass()
        stopped.withLock { $0 = true }
    }
}

final class FakeDatagramListener: DatagramListener {
    let datagrams: AsyncStream<HostDatagram>
    private let continuation: AsyncStream<HostDatagram>.Continuation
    private let closing: FakeGate
    private let state = Mutex((stopped: false, replies: [HostPeer: [Data]]()))

    init(closing: FakeGate) {
        (datagrams, continuation) = AsyncStream.makeStream()
        self.closing = closing
    }

    var isStopped: Bool { state.withLock { $0.stopped } }

    func receive(_ datagram: HostDatagram) {
        continuation.yield(datagram)
    }

    func replies(to peer: HostPeer) -> [Data] {
        state.withLock { $0.replies[peer] ?? [] }
    }

    func send(_ data: Data, to peer: HostPeer) async throws {
        state.withLock { $0.replies[peer, default: []].append(data) }
    }

    func stop() async {
        continuation.finish()
        await closing.pass()
        state.withLock { $0.stopped = true }
    }
}

// The two directions of an in-memory connection between a client and the forward.
public final class FakeConnection: Sendable {
    struct Direction {
        var bytes = Data()
        var ended = false
        var reset = false
    }

    private let state = Mutex((toForward: Direction(), toClient: Direction(), closed: false))
    private let changes = FakeSignal()

    // What one side reads: bytes, nil at the end, or an error after a reset.
    func read(toForward: Bool, upTo count: Int) async throws -> Data? {
        while true {
            let seen = changes.version
            let result = state.withLock { state -> Result<Data?, POSIXError>? in
                var direction = toForward ? state.toForward : state.toClient
                defer {
                    if toForward { state.toForward = direction } else { state.toClient = direction }
                }
                if direction.reset { return .failure(POSIXError(.ECONNRESET)) }
                if !direction.bytes.isEmpty {
                    let data = direction.bytes.prefix(count)
                    direction.bytes.removeFirst(data.count)
                    return .success(Data(data))
                }
                return direction.ended ? .success(nil) : nil
            }
            if let result { return try result.get() }
            await changes.wait(after: seen)
            try Task.checkCancellation()
        }
    }

    func write(toForward: Bool, _ data: Data) throws {
        try state.withLock { state in
            let direction = toForward ? state.toForward : state.toClient
            guard !direction.reset else { throw POSIXError(.ECONNRESET) }
            guard !direction.ended else { throw POSIXError(.EPIPE) }
            if toForward { state.toForward.bytes.append(data) } else { state.toClient.bytes.append(data) }
        }
        changes.changed()
    }

    func finish(toForward: Bool) {
        state.withLock { state in
            if toForward { state.toForward.ended = true } else { state.toClient.ended = true }
        }
        changes.changed()
    }

    // A reset fails both sides' reads; a close ends what the other side reads.
    func close(byForward: Bool, reset: Bool) {
        state.withLock { state in
            if reset {
                state.toForward.reset = true
                state.toClient.reset = true
            } else if byForward {
                state.toClient.ended = true
            } else {
                state.toForward.ended = true
            }
            if byForward { state.closed = true }
        }
        changes.changed()
    }

    var isReset: Bool { state.withLock { $0.toClient.reset } }
    var isClosedByForward: Bool { state.withLock { $0.closed } }
}

struct FakeHostStream: HostStream {
    let connection: FakeConnection
    let peer: HostPeer

    func read(upTo count: Int) async throws -> Data? {
        try await connection.read(toForward: true, upTo: count)
    }

    func write(_ data: Data) async throws {
        try connection.write(toForward: false, data)
    }

    func finishWriting() async {
        connection.finish(toForward: false)
    }

    func close(reset: Bool) {
        connection.close(byForward: true, reset: reset)
    }
}

public struct FakeClient: Sendable {
    let connection: FakeConnection

    public func write(_ data: Data) throws {
        try connection.write(toForward: true, data)
    }

    // The client's end of writing, as shutdown(SHUT_WR).
    public func finish() {
        connection.finish(toForward: true)
    }

    public func read(upTo count: Int = 1 << 20) async throws -> Data? {
        try await connection.read(toForward: false, upTo: count)
    }

    // Everything until the forward's end of writing.
    public func readAll() async throws -> Data {
        var data = Data()
        while let chunk = try await read() {
            data.append(chunk)
        }
        return data
    }

    public func reset() {
        connection.close(byForward: false, reset: true)
    }

    public var wasReset: Bool { connection.isReset }
    public var wasClosed: Bool { connection.isClosedByForward }
}

// A stream for the worker and the client's end of it, as a socket pair gives them.
public struct FakeConnectionPair: Sendable {
    public let forward: any HostStream
    public let client: FakeClient

    public init(peer: HostPeer = .local) {
        let connection = FakeConnection()
        forward = FakeHostStream(connection: connection, peer: peer)
        client = FakeClient(connection: connection)
    }
}

// While it is held, each pass waits for the release.
final class FakeGate: Sendable {
    private let state = Mutex<(held: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    var waiting: Int {
        state.withLock { $0.waiters.count }
    }

    func hold() {
        state.withLock { $0.held = true }
    }

    func release() {
        let waiters = state.withLock { state in
            state.held = false
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    func pass() async {
        await withCheckedContinuation { continuation in
            let now = state.withLock { state in
                guard state.held else { return true }
                state.waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }
}

// Wakes those that wait for a change, without polling.
final class FakeSignal: Sendable {
    private let state = Mutex<(version: UInt64, waiters: [UUID: CheckedContinuation<Void, Never>])>((0, [:]))

    var version: UInt64 {
        state.withLock { $0.version }
    }

    func changed() {
        let waiters = state.withLock { state in
            state.version &+= 1
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    // Once the version is past `seen`, or the task is cancelled.
    func wait(after seen: UInt64) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now = state.withLock { state in
                    guard state.version == seen, !Task.isCancelled else { return true }
                    state.waiters[id] = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
        }
    }

    // Once the version is past `seen`, or `limit` passes.
    func wait(after seen: UInt64, upTo limit: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.wait(after: seen) }
            group.addTask { try? await Task.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
    }
}
