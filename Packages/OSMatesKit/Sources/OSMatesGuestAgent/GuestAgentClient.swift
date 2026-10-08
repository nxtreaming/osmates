import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The guest is untrusted: a bad reply closes the connection, and every request has a deadline.
public final class GuestAgentClient: GuestAgent {
    // Only root can listen on a vsock port below 1024 in a Linux guest.
    public static let port: UInt32 = 1023
    public static let protocolVersion = 2
    // A message's JSON and the bytes it carries, each at most this long.
    public static let maximumMessage = 1 << 20
    // A request that waits in the agent gets this much longer to answer.
    static let waitMargin = Duration.seconds(10)

    // A JSON-RPC object and the bytes of a file or a stream that go with it, which stay out of the JSON.
    struct Message: Equatable {
        var json: Data
        var data = Data()
    }

    private struct State {
        var nextID = 0
        var pending: [Int: CheckedContinuation<Message, any Error>] = [:]
        // Requests given up on, by a deadline or a cancelled task, whose replies may still come.
        var abandoned: Set<Int> = []
        var buffer = Data()
        var closure: ServiceError?
    }

    private let connection: FileHandle
    private let replyTimeout: Duration
    private let state = Mutex(State())
    private let writes = DispatchQueue(label: "com.osmates.OSMates.guest-agent.writes")

    private init(connection: FileHandle, replyTimeout: Duration) {
        self.connection = connection
        self.replyTimeout = replyTimeout
    }

    public static func connect(over connection: FileHandle, replyTimeout: Duration = .seconds(30)) async throws
        -> GuestAgentClient
    {
        // Without this, a write after the guest hangs up raises SIGPIPE and ends the worker and its machine.
        var on: Int32 = 1
        guard
            setsockopt(
                connection.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else {
            let reason = String(cString: strerror(errno))
            try? connection.close()
            throw ServiceError.guestAgentUnavailable("The connection cannot be configured: \(reason)")
        }
        let client = GuestAgentClient(connection: connection, replyTimeout: replyTimeout)
        connection.readabilityHandler = { [weak client] handle in
            client?.receive(handle.availableData)
        }
        do {
            let hello: Hello = try await client.call("hello", HelloParams(version: protocolVersion))
            guard hello.version == protocolVersion else {
                throw client.violation("The agent answered with protocol version \(hello.version).")
            }
        } catch {
            client.close(because: .guestAgentUnavailable("The agent did not greet the host."))
            throw error
        }
        return client
    }

    deinit {
        close(because: .guestAgentUnavailable("The connection was closed."))
    }

    public var isConnected: Bool {
        state.withLock { $0.closure == nil }
    }

    public func startProcess(_ request: GuestProcessRequest) async throws -> String {
        let params = StartParams(
            argv: request.arguments, env: request.environment, cwd: request.workingDirectory, user: request.user,
            stdin: request.takesInput, timeoutMs: request.timeout.map(Self.milliseconds))
        let started: Started = try await call("process/start", params)
        guard !started.process.isEmpty, started.process.count <= 64, started.process.allSatisfy(\.isHexDigit) else {
            throw violation("The agent named a process \(started.process).")
        }
        return started.process
    }

    public func writeInput(_ data: Data, closing: Bool, to process: String, waiting wait: Duration) async throws
        -> Int
    {
        let params = InputParams(process: process, close: closing, waitMs: Self.milliseconds(wait))
        let input: Accepted = try await call("process/input", params, data: data, timeout: wait + Self.waitMargin)
        guard (0...data.count).contains(input.accepted) else {
            throw violation("The agent took \(input.accepted) of \(data.count) bytes.")
        }
        return input.accepted
    }

    public func readOutput(
        _ stream: GuestOutputStream, of process: String, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        let params = OutputParams(
            process: process, stream: stream.rawValue, offset: offset, max: length, waitMs: Self.milliseconds(wait))
        let (output, data): (Output, Data) = try await exchange(
            "process/output", params, timeout: wait + Self.waitMargin)
        guard output.offset == offset, data.count <= length else {
            throw violation("The agent sent output that does not fit its request.")
        }
        return GuestOutputChunk(data: data, offset: offset, isEnd: output.end)
    }

    public func waitForProcess(_ process: String, upTo wait: Duration) async throws -> GuestProcessState {
        let state: ProcessState = try await call(
            "process/wait", WaitParams(process: process, waitMs: Self.milliseconds(wait)),
            timeout: wait + Self.waitMargin)
        return GuestProcessState(
            isRunning: state.running, exitCode: state.exitCode, signal: state.signal, timedOut: state.timedOut)
    }

    public func signalProcess(_ process: String, with signal: GuestSignal) async throws {
        let _: Empty = try await call("process/signal", SignalParams(process: process, signal: signal.rawValue))
    }

    public func releaseProcess(_ process: String) async throws {
        let _: Empty = try await call("process/release", ProcessParams(process: process))
    }

    public func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        let (chunk, data): (Chunk, Data) = try await exchange(
            "file/read", ReadParams(path: path, offset: offset, length: length))
        // Chunks are put together by their offsets, so only the file's last one may be short.
        guard data.count == length || (chunk.eof && data.count < length) else {
            throw violation("The agent sent a chunk of a file that does not fit its request.")
        }
        return GuestFileChunk(data: data, isEnd: chunk.eof)
    }

    public func write(_ chunk: GuestFileWrite) async throws {
        let params = WriteParams(
            path: chunk.path, offset: chunk.offset, truncate: chunk.truncates, mode: chunk.mode, owner: chunk.owner)
        let _: Empty = try await call("file/write", params, data: chunk.data)
    }

    public func status(ofFile path: String) async throws -> GuestFileStatus {
        try await call("file/stat", PathParams(path: path))
    }

    // Reading a large file through takes a while.
    public func digest(ofFile path: String) async throws -> GuestFileDigest {
        let digest: GuestFileDigest = try await call("file/digest", PathParams(path: path), timeout: .seconds(300))
        guard digest.sha256.count == 64, digest.sha256.allSatisfy(\.isHexDigit) else {
            throw violation("The agent sent a digest that is not SHA-256.")
        }
        return digest
    }

    public func flushDisks() async throws {
        let _: Empty = try await call("disk/flush", Empty(), timeout: .seconds(60))
    }

    public func setClock(to date: Date) async throws {
        let interval = date.timeIntervalSince1970
        let seconds = interval.rounded(.down)
        let params = ClockParams(
            seconds: Int64(seconds), nanoseconds: min(UInt32((interval - seconds) * 1e9), 999_999_999))
        let _: Empty = try await call("clock/set", params)
    }

    public func info() async throws -> GuestInfo {
        try await call("guest/info", Empty())
    }

    public func sessionState() async throws -> GuestSessionState {
        let session: Session = try await call("session/state", Empty())
        return GuestSessionState(
            isGraphical: session.graphical, user: session.user, showsLoginScreen: session.loginScreen,
            isLocked: session.locked, dialogs: session.dialogs.compactMap(GuestDialog.init(rawValue:)))
    }

    public func setClipboard(_ text: String) async throws {
        let _: Empty = try await call("clipboard/set", ClipboardParams(text: text), timeout: .seconds(20))
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return max(0, seconds * 1000 + attoseconds / 1_000_000_000_000_000)
    }

    // MARK: - Requests

    // A request whose answer carries no bytes.
    private func call<Params: Encodable, Value: Decodable>(
        _ method: String, _ params: Params, data: Data = Data(), timeout: Duration? = nil
    ) async throws -> Value {
        let (value, bytes): (Value, Data) = try await exchange(method, params, data: data, timeout: timeout)
        guard bytes.isEmpty else { throw violation("The agent sent bytes that \(method) does not answer with.") }
        return value
    }

    private func exchange<Params: Encodable, Value: Decodable>(
        _ method: String, _ params: Params, data: Data = Data(), timeout: Duration? = nil
    ) async throws -> (Value, Data) {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        let json: Data
        do {
            json = try JSONEncoder().encode(Request(id: id, method: method, params: params))
        } catch {
            throw ServiceError.invalidGuestRequest(String(describing: error))
        }
        guard json.count <= Self.maximumMessage, data.count <= Self.maximumMessage else {
            throw ServiceError.invalidGuestRequest("The request is larger than \(Self.maximumMessage) bytes.")
        }
        let limit = timeout ?? replyTimeout
        let deadline = Task { [weak self] in
            try await Task.sleep(for: limit)
            self?.abandon(
                id, with: ServiceError.guestAgentUnavailable("The agent did not answer \(method) within \(limit)."))
        }
        defer { deadline.cancel() }

        let reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // A task cancelled before this point finds nothing to abandon, so it is asked here as well.
                let failure: (any Error)? = state.withLock { state in
                    if let closure = state.closure { return closure }
                    if Task.isCancelled { return CancellationError() }
                    state.pending[id] = continuation
                    return nil
                }
                if let failure {
                    continuation.resume(throwing: failure)
                    return
                }
                send(Message(json: json, data: data))
            }
        } onCancel: {
            abandon(id, with: CancellationError())
        }
        return (try decodeResult(of: reply.json), reply.data)
    }

    // On the wire: the JSON's length and the bytes' length as big-endian 32-bit numbers, the JSON, the bytes.
    private func send(_ message: Message) {
        var frame = Data(capacity: 8 + message.json.count + message.data.count)
        for length in [message.json.count, message.data.count] {
            withUnsafeBytes(of: UInt32(length).bigEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(message.json)
        frame.append(message.data)
        writes.async { [connection, frame] in
            do {
                try connection.write(contentsOf: frame)
            } catch {
                self.close(because: .guestAgentUnavailable("The request could not be sent: \(error)"))
            }
        }
    }

    private func decodeResult<Value: Decodable>(of reply: Data) throws -> Value {
        let decoded: Reply<Value>
        do {
            decoded = try JSONDecoder().decode(Reply<Value>.self, from: reply)
        } catch {
            throw violation("The agent sent a reply that does not fit its request: \(error)")
        }
        if let error = decoded.error {
            switch error.code {
            case RPCError.helloRequired, RPCError.unsupportedVersion:
                throw ServiceError.guestAgentUnavailable(error.message)
            case RPCError.noSuchProcess:
                throw ServiceError.noSuchGuestProcess(error.message)
            case RPCError.outputDiscarded:
                throw ServiceError.guestOutputDiscarded(available: error.data?.available ?? 0)
            case RPCError.inputClosed:
                throw ServiceError.guestInputClosed
            case RPCError.unavailable:
                throw ServiceError.guestFeatureUnavailable(error.message)
            default:
                throw ServiceError.guestRequestFailed(error.message)
            }
        }
        guard let result = decoded.result else { throw violation("The agent sent a reply with no result.") }
        return result
    }

    // MARK: - Replies

    private func receive(_ data: Data) {
        guard !data.isEmpty else {
            return close(because: .guestAgentUnavailable("The guest closed the connection."))
        }
        let messages: [Message]
        do {
            messages = try state.withLock { state in
                state.buffer.append(data)
                return try Self.takeMessages(from: &state.buffer)
            }
        } catch {
            return close(because: .guestAgentUnavailable(String(describing: error)))
        }
        for message in messages {
            guard let id = try? JSONDecoder().decode(ReplyID.self, from: message.json).id else {
                return close(because: .guestAgentUnavailable("The agent sent a message that is no reply."))
            }
            let (continuation, wasAbandoned) = state.withLock { state in
                (state.pending.removeValue(forKey: id), state.abandoned.remove(id) != nil)
            }
            if let continuation {
                continuation.resume(returning: message)
            } else if !wasAbandoned {
                return close(because: .guestAgentUnavailable("The agent sent a message that answers no request."))
            }
        }
    }

    static func takeMessages(from buffer: inout Data) throws -> [Message] {
        var messages: [Message] = []
        var start = buffer.startIndex
        while buffer.endIndex - start >= 8 {
            let json = buffer[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
            let data = buffer[start + 4..<start + 8].reduce(0) { $0 << 8 | Int($1) }
            guard (1...maximumMessage).contains(json), data <= maximumMessage else {
                throw GuestAgentProtocolError("The agent sent a message of \(json) and \(data) bytes.")
            }
            guard buffer.endIndex - start - 8 >= json + data else { break }
            let body = start + 8
            messages.append(
                Message(json: Data(buffer[body..<body + json]), data: Data(buffer[body + json..<body + json + data])))
            start = body + json + data
        }
        buffer = Data(buffer[start...])
        return messages
    }

    // Gives up on a request. Its reply, if it still comes, is dropped rather than taken for one nobody asked for.
    // An agent that leaves more requests unanswered than it works on at once has stopped answering.
    private func abandon(_ id: Int, with error: any Error) {
        let (continuation, unanswered) = state.withLock { state -> (CheckedContinuation<Message, any Error>?, Int) in
            guard let continuation = state.pending.removeValue(forKey: id) else { return (nil, 0) }
            state.abandoned.insert(id)
            return (continuation, state.abandoned.count)
        }
        continuation?.resume(throwing: error)
        if unanswered > Self.maximumUnanswered {
            close(because: .guestAgentUnavailable("The agent left \(unanswered) requests unanswered."))
        }
    }

    // The agent works on at most this many requests of a connection at once.
    static let maximumUnanswered = 64

    private func violation(_ reason: String) -> ServiceError {
        let error = ServiceError.guestAgentUnavailable(reason)
        close(because: error)
        return error
    }

    private func close(because reason: ServiceError) {
        let pending: [CheckedContinuation<Message, any Error>]? = state.withLock { state in
            guard state.closure == nil else { return nil }
            state.closure = reason
            state.abandoned = []
            defer { state.pending = [:] }
            return Array(state.pending.values)
        }
        guard let pending else { return }
        connection.readabilityHandler = nil
        // Shutting the socket down ends a write that a guest blocks by not reading; the queue then closes it.
        Darwin.shutdown(connection.fileDescriptor, SHUT_RDWR)
        writes.async { [connection] in
            try? connection.close()
        }
        for continuation in pending {
            continuation.resume(throwing: reason)
        }
    }
}

struct GuestAgentProtocolError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

// MARK: - Messages

private struct Request<Params: Encodable>: Encodable {
    let jsonrpc = "2.0"
    let id: Int
    let method: String
    let params: Params
}

private struct ReplyID: Decodable {
    let id: Int
}

private struct Reply<Value: Decodable>: Decodable {
    let result: Value?
    let error: RPCError?
}

private struct RPCError: Decodable {
    static let helloRequired = -32001
    static let unsupportedVersion = -32002
    static let noSuchProcess = -32004
    static let outputDiscarded = -32005
    static let inputClosed = -32006
    static let unavailable = -32007

    struct Details: Decodable {
        let available: UInt64?
    }

    let code: Int
    let message: String
    let data: Details?
}

private struct Empty: Codable {}

private struct HelloParams: Encodable {
    let version: Int
}

private struct Hello: Decodable {
    let version: Int
}

private struct StartParams: Encodable {
    let argv: [String]
    let env: [String: String]
    let cwd: String?
    let user: String?
    let stdin: Bool
    let timeoutMs: Int64?
}

private struct Started: Decodable {
    let process: String
}

private struct ProcessParams: Encodable {
    let process: String
}

private struct InputParams: Encodable {
    let process: String
    let close: Bool
    let waitMs: Int64
}

private struct Accepted: Decodable {
    let accepted: Int
}

private struct OutputParams: Encodable {
    let process: String
    let stream: String
    let offset: UInt64
    let max: Int
    let waitMs: Int64
}

private struct Output: Decodable {
    let offset: UInt64
    let end: Bool
}

private struct WaitParams: Encodable {
    let process: String
    let waitMs: Int64
}

private struct ProcessState: Decodable {
    let running: Bool
    let exitCode: Int32?
    let signal: Int32?
    let timedOut: Bool
}

private struct SignalParams: Encodable {
    let process: String
    let signal: String
}

private struct PathParams: Encodable {
    let path: String
}

private struct Session: Decodable {
    let graphical: Bool
    let user: String?
    let loginScreen: Bool
    let locked: Bool?
    let dialogs: [String]
}

private struct ClipboardParams: Encodable {
    let text: String
}

private struct ReadParams: Encodable {
    let path: String
    let offset: UInt64
    let length: Int
}

private struct Chunk: Decodable {
    let eof: Bool
}

private struct WriteParams: Encodable {
    let path: String
    let offset: UInt64
    let truncate: Bool
    let mode: UInt16?
    let owner: String?
}

private struct ClockParams: Encodable {
    let seconds: Int64
    let nanoseconds: UInt32
}
