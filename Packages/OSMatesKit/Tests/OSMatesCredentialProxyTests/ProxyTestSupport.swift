import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

@testable import OSMatesCredentialProxy

// One direction of an in-memory connection: chunks in order, then its end.
final class MemoryPipe: Sendable {
    private struct State {
        var chunks: [[UInt8]] = []
        var finished = false
        var waiter: CheckedContinuation<[UInt8]?, any Error>?
        var failure: (any Error)?
    }

    private let state = Mutex(State())

    func write(_ bytes: [UInt8]) {
        let waiter = state.withLock { state -> CheckedContinuation<[UInt8]?, any Error>? in
            guard !state.finished, !bytes.isEmpty else { return nil }
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.chunks.append(bytes)
            return nil
        }
        waiter?.resume(returning: bytes)
    }

    func finish() {
        let waiter = state.withLock { state -> CheckedContinuation<[UInt8]?, any Error>? in
            state.finished = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: nil)
    }

    func fail(_ error: any Error) {
        let waiter = state.withLock { state -> CheckedContinuation<[UInt8]?, any Error>? in
            state.failure = error
            state.finished = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(throwing: error)
    }

    func read(within limit: Duration) async throws -> [UInt8]? {
        let timer = Task { [weak self] in
            try await Task.sleep(for: limit)
            self?.fail(ChannelTimeout())
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            state.withLock { state in
                if !state.chunks.isEmpty {
                    continuation.resume(returning: state.chunks.removeFirst())
                } else if let failure = state.failure {
                    continuation.resume(throwing: failure)
                } else if state.finished {
                    continuation.resume(returning: nil)
                } else {
                    state.waiter = continuation
                }
            }
        }
    }
}

// Each end of an in-memory connection reads what the other wrote.
final class MemoryChannel: ByteChannel, Sendable {
    let inbound: MemoryPipe
    let outbound: MemoryPipe
    private let cancelled = Mutex(false)

    init(inbound: MemoryPipe, outbound: MemoryPipe) {
        self.inbound = inbound
        self.outbound = outbound
    }

    static func pair() -> (MemoryChannel, MemoryChannel) {
        let one = MemoryPipe()
        let other = MemoryPipe()
        return (MemoryChannel(inbound: one, outbound: other), MemoryChannel(inbound: other, outbound: one))
    }

    var isCancelled: Bool { cancelled.withLock { $0 } }

    func read(within limit: Duration) async throws -> [UInt8]? {
        try await inbound.read(within: limit)
    }

    func write(_ bytes: [UInt8]) async throws {
        guard !isCancelled else { throw ChannelClosed() }
        outbound.write(bytes)
    }

    func write(_ text: String) async throws {
        try await write(Array(text.utf8))
    }

    func finish() async {
        outbound.finish()
    }

    func cancel() {
        cancelled.withLock { $0 = true }
        outbound.finish()
        inbound.fail(ChannelClosed())
    }

    // Everything until the other end finished or `limit` passed.
    func readAll(within limit: Duration = .seconds(5)) async -> [UInt8] {
        var bytes: [UInt8] = []
        while let chunk = try? await read(within: limit) {
            bytes += chunk
        }
        return bytes
    }
}

// A service on the far end of each connection the proxy opens, which a test scripts.
final class FakeService: UpstreamConnecting, Sendable {
    private let handler: @Sendable (MemoryChannel) async -> Void
    private let state = Mutex<(connects: Int, failure: UpstreamFailure?, received: [[UInt8]])>((0, nil, []))

    init(failure: UpstreamFailure? = nil, _ handler: @escaping @Sendable (MemoryChannel) async -> Void) {
        self.handler = handler
        state.withLock { $0.failure = failure }
    }

    var connects: Int { state.withLock { $0.connects } }

    func connect(to host: CredentialHost, policy: EgressPolicy) async throws -> any ByteChannel {
        if let failure = state.withLock({ $0.failure }) { throw failure }
        state.withLock { $0.connects += 1 }
        let (proxySide, serviceSide) = MemoryChannel.pair()
        let handler = handler
        Task { await handler(serviceSide) }
        return proxySide
    }

    // What a test service read: one request head, its body by its framing.
    static func readRequest(from channel: MemoryChannel) async throws
        -> (head: ProxyRequestHead, body: [UInt8])?
    {
        let reader = ChannelReader(channel, wait: .seconds(5))
        guard
            let (head, framing) = try await reader.head({ bytes throws(HTTPRefusal) in
                try HTTPMessageReader.requestHead(bytes).map { (($0.head, $0.framing), $0.consumed) }
            })
        else { return nil }
        return (head, try await body(framing, from: reader))
    }

    static func body(_ framing: BodyFraming, from reader: ChannelReader) async throws -> [UInt8] {
        switch framing {
        case .none:
            return []
        case .length(let length):
            while reader.buffer.count < length, try await reader.fill() {}
            return reader.take(Int(length))
        case .close:
            while try await reader.fill() {}
            return reader.takeAll()
        case .chunked:
            var decoder = ChunkedDecoder()
            var body: [UInt8] = []
            while !decoder.isDone {
                if reader.isEmpty { try await reader.fill() }
                let (events, rest) = try decoder.feed(reader.takeAll()[...])
                reader.replace(with: rest)
                for case .data(let bytes) in events { body += bytes }
            }
            return body
        }
    }
}

// A response as the guest read it.
struct GuestResponse {
    var head: ProxyResponseHead
    var body: [UInt8]
    var trailers: [ProxyField] = []

    var text: String { String(decoding: body, as: UTF8.self) }

    func value(_ name: String) -> String? {
        head.values(of: name).first.map { String(decoding: $0, as: UTF8.self) }
    }

    static func read(from channel: MemoryChannel, method: String = "GET") async throws -> GuestResponse? {
        let reader = ChannelReader(channel, wait: .seconds(5))
        return try await read(from: reader, method: method)
    }

    static func read(from reader: ChannelReader, method: String = "GET") async throws -> GuestResponse? {
        guard
            let (head, framing) = try await reader.head({ bytes throws(HTTPRefusal) in
                try HTTPMessageReader.responseHead(bytes, method: method).map { (($0.head, $0.framing), $0.consumed) }
            })
        else { return nil }
        guard framing == .chunked else {
            return GuestResponse(head: head, body: try await FakeService.body(framing, from: reader))
        }
        var decoder = ChunkedDecoder()
        var body: [UInt8] = []
        var trailers: [ProxyField] = []
        while !decoder.isDone {
            if reader.isEmpty { try await reader.fill() }
            let (events, rest) = try decoder.feed(reader.takeAll()[...])
            reader.replace(with: rest)
            for event in events {
                switch event {
                case .data(let bytes): body += bytes
                case .end(let fields): trailers = fields
                }
            }
        }
        return GuestResponse(head: head, body: body, trailers: trailers)
    }
}

enum ProxyFixtures {
    static let host = CredentialHost(name: "api.example.com")
    static let machine = VirtualMachineID()
    static let token = CredentialID()
    static let basic = CredentialID()
    static let tokenValue = Data("s3cr3t-t0ken/value+1".utf8)
    static let basicValue = Data("p@ss:word".utf8)
    static let tokenPlaceholder = "osm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    static let basicPlaceholder = "osm_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

    static func entries(tokenEnds: Date? = nil) -> [CredentialPlanEntry] {
        [
            CredentialPlanEntry(
                credential: token, name: "api-token", placeholder: tokenPlaceholder,
                uses: [CredentialUse(host: host, place: .header(field: "Authorization", prefix: "Bearer "))],
                value: tokenValue, expires: tokenEnds),
            CredentialPlanEntry(
                credential: basic, name: "git", placeholder: basicPlaceholder,
                uses: [CredentialUse(host: CredentialHost(name: "git.example.com"), place: .basic)], value: basicValue),
        ]
    }

    static func plan(_ entries: [CredentialPlanEntry] = entries()) -> ProxyPlan {
        ProxyPlan(entries: entries, policy: EgressPolicy(mode: .open))
    }
}

// What an exchange emitted.
final class ExchangeRecorder: Sendable {
    let list = Mutex<[CredentialExchange]>([])
}

// The proxy's exchange over in-memory channels, with the guest's end for the test.
final class ExchangeRig: Sendable {
    let guest: MemoryChannel
    let recorder = ExchangeRecorder()
    let run: Task<Void, Never>

    init(
        host: CredentialHost = ProxyFixtures.host, plan: ProxyPlan? = ProxyFixtures.plan(), service: FakeService,
        timing: ProxyExchange.Timing = ProxyExchange.Timing()
    ) {
        let (proxySide, guestSide) = MemoryChannel.pair()
        guest = guestSide
        let recorder = recorder
        let exchange = ProxyExchange(
            guest: proxySide, host: host, machine: ProxyFixtures.machine, plan: { plan },
            grantEnd: { _ in try? await Task.sleep(for: .seconds(3600)) }, connector: service,
            emit: { record in recorder.list.withLock { $0.append(record) } }, timing: timing)
        run = Task { await exchange.run() }
    }

    var recorded: [CredentialExchange] {
        recorder.list.withLock { $0 }
    }
}
