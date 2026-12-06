import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesGuestAgent

// The guest's clock, which a test stops and starts as a machine waiting for disk space does.
final class FrozenClock: Sendable {
    private struct State {
        var since: ContinuousClock.Instant?
        var total = Duration.zero
    }

    private let state = Mutex(State())

    func freeze() {
        state.withLock { $0.since = .now }
    }

    func thaw() {
        state.withLock { state in
            guard let since = state.since else { return }
            state.total += .now - since
            state.since = nil
        }
    }

    var frozenTime: @Sendable () -> Duration {
        { [self] in state.withLock { $0.total + ($0.since.map { .now - $0 } ?? .zero) } }
    }
}

// A guest held from shortly before a request's deadline, once armed: the request's first look at the guest's clock
// marks its start, and the hold begins 20 ms before its limit and never ends.
final class HoldNearTheDeadline: Sendable {
    private struct State {
        var isArmed = false
        var start: ContinuousClock.Instant?
        var looks = 0
    }

    private let limit: Duration
    private let state = Mutex(State())

    init(limit: Duration) {
        self.limit = limit
    }

    func arm() {
        state.withLock { $0.isArmed = true }
    }

    var looks: Int {
        state.withLock { $0.looks }
    }

    var frozenTime: @Sendable () -> Duration {
        { [self] in
            state.withLock { state in
                guard state.isArmed else { return .zero }
                state.looks += 1
                guard let start = state.start else {
                    state.start = ContinuousClock.now
                    return .zero
                }
                return max(.zero, ContinuousClock.now - (start + limit - .milliseconds(20)))
            }
        }
    }
}

// The guest's end of a connection, which answers as a test says.
final class ScriptedAgent: Sendable {
    typealias Message = GuestAgentChannel.Message

    enum Answer: Sendable {
        case send([Message])
        // Answers after the host has stopped waiting.
        case late(Message, after: Duration)
        // Answers once the test signals, or after 10 seconds.
        case held(Message, until: DispatchSemaphore)
        // Bytes as they are, for what no message is.
        case raw(Data)
        case silence
        case hangUp
    }

    // `data` is the bytes that came with the request.
    typealias Responder = @Sendable (_ id: Int, _ method: String, _ params: [String: Any], _ data: Data) -> Answer

    // Answers a hello, given its id and params.
    typealias Greeter = @Sendable (_ id: Int, _ params: [String: Any]) -> Message

    static var identity: [String: Any] {
        ["version": "0.2.0", "build": String(repeating: "3fa2c1d0", count: 8), "os": "linux", "arch": "aarch64"]
    }

    // Answers every hello with this result, or with this error.
    static func greeting(result: [String: Any]) -> Greeter {
        let json = try! JSONSerialization.data(withJSONObject: result)
        return { id, _ in ScriptedAgent.result(id, try! JSONSerialization.jsonObject(with: json)) }
    }

    static func greeting(error code: Int, message: String, details: [String: Any]) -> Greeter {
        let json = try! JSONSerialization.data(withJSONObject: details)
        return { id, _ in
            ScriptedAgent.error(
                id, code: code, message: message,
                details: try! JSONSerialization.jsonObject(with: json) as? [String: Any])
        }
    }

    let host: FileHandle

    init(
        hello: @escaping Greeter = { id, _ in
            ScriptedAgent.result(id, ["version": 2, "identity": ScriptedAgent.identity])
        },
        _ respond: @escaping Responder
    ) throws {
        var descriptors: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        host = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let guest = descriptors[1]
        var on: Int32 = 1
        setsockopt(guest, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Thread {
            defer { close(guest) }
            while let message = Self.readMessage(from: guest),
                let request = try? JSONSerialization.jsonObject(with: message.json) as? [String: Any],
                let id = request["id"] as? Int, let method = request["method"] as? String
            {
                let params = request["params"] as? [String: Any] ?? [:]
                let answer = method == "hello" ? .send([hello(id, params)]) : respond(id, method, params, message.data)
                switch answer {
                case .send(let messages):
                    for message in messages {
                        Self.write(Self.frame(message), to: guest)
                    }
                case .late(let message, let delay):
                    Thread.sleep(
                        forTimeInterval: Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18)
                    Self.write(Self.frame(message), to: guest)
                case .held(let message, let release):
                    _ = release.wait(timeout: .now() + 10)
                    Self.write(Self.frame(message), to: guest)
                case .raw(let bytes):
                    Self.write(bytes, to: guest)
                case .silence:
                    continue
                case .hangUp:
                    return
                }
            }
        }.start()
    }

    func connection(
        replyTimeout: Duration = .seconds(5), frozenTime: @escaping @Sendable () -> Duration = { .zero },
        clock: any Clock<Duration> = SuspendingClock()
    ) async throws -> GuestAgentConnection {
        try await GuestAgentClient.connect(
            over: host, replyTimeout: replyTimeout, frozenTime: frozenTime, clock: clock)
    }

    func connect(
        replyTimeout: Duration = .seconds(5), frozenTime: @escaping @Sendable () -> Duration = { .zero },
        clock: any Clock<Duration> = SuspendingClock()
    ) async throws -> any GuestAgent {
        try #require(try await connection(replyTimeout: replyTimeout, frozenTime: frozenTime, clock: clock).agent)
    }

    static func result(_ id: Int, _ result: Any, data: Data = Data()) -> Message {
        Message(
            json: try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result]),
            data: data)
    }

    static func error(_ id: Int, code: Int, message: String, details: [String: Any]? = nil) -> Message {
        var error: [String: Any] = ["code": code, "message": message]
        error["data"] = details
        return Message(json: try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "error": error]))
    }

    static func header(json: Int, data: Int) -> Data {
        var header = Data()
        for length in [json, data] {
            withUnsafeBytes(of: UInt32(length).bigEndian) { header.append(contentsOf: $0) }
        }
        return header
    }

    static func frame(_ message: Message) -> Data {
        header(json: message.json.count, data: message.data.count) + message.json + message.data
    }

    static func write(_ data: Data, to descriptor: Int32) {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                guard count > 0 else { return }
                offset += count
            }
        }
    }

    static func readMessage(from descriptor: Int32) -> Message? {
        guard let header = read(8, from: descriptor) else { return nil }
        let json = header.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        let data = header.suffix(4).reduce(0) { $0 << 8 | Int($1) }
        guard let body = read(json + data, from: descriptor) else { return nil }
        return Message(json: Data(body.prefix(json)), data: Data(body.dropFirst(json)))
    }

    private static func read(_ count: Int, from descriptor: Int32) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let received = data.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress! + offset, count - offset)
            }
            guard received > 0 else { return nil }
            offset += received
        }
        return data
    }
}
