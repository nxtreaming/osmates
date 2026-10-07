import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The guest is untrusted: a bad reply closes the connection, and every request has a deadline.
public final class GuestAgentClient: GuestAgent {
    // Only root can listen on a vsock port below 1024 in a Linux guest.
    public static let port: UInt32 = 1023
    public static let protocolVersion = 1
    public static let maximumMessage = 1 << 20
    // The agent replies only after it has killed a command that ran out of time.
    static let commandMargin = Duration.seconds(10)

    private struct State {
        var nextID = 0
        var pending: [Int: CheckedContinuation<Data, any Error>] = [:]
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

    public func run(_ command: GuestCommand) async throws -> GuestCommandResult {
        let (seconds, attoseconds) = command.timeout.components
        let params = ExecParams(
            argv: command.arguments,
            env: command.environment,
            cwd: command.workingDirectory,
            user: command.user,
            stdin: command.standardInput,
            timeoutMs: max(1, seconds * 1000 + attoseconds / 1_000_000_000_000_000),
            outputLimit: command.outputLimit
        )
        let outcome: ExecOutcome = try await call("exec", params, timeout: command.timeout + Self.commandMargin)
        guard outcome.stdout.count <= command.outputLimit, outcome.stderr.count <= command.outputLimit else {
            throw violation("The agent sent more output than the command's limit.")
        }
        return GuestCommandResult(
            exitCode: outcome.exitCode,
            signal: outcome.signal,
            standardOutput: outcome.stdout,
            standardError: outcome.stderr,
            standardOutputTruncated: outcome.stdoutTruncated,
            standardErrorTruncated: outcome.stderrTruncated,
            timedOut: outcome.timedOut
        )
    }

    public func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        let chunk: Chunk = try await call("file/read", ReadParams(path: path, offset: offset, length: length))
        guard chunk.data.count <= length else { throw violation("The agent sent more of a file than was asked for.") }
        return GuestFileChunk(data: chunk.data, isEnd: chunk.eof)
    }

    public func write(_ chunk: GuestFileWrite) async throws {
        let params = WriteParams(
            path: chunk.path, offset: chunk.offset, data: chunk.data, truncate: chunk.truncates, mode: chunk.mode,
            owner: chunk.owner)
        let _: Empty = try await call("file/write", params)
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

    // MARK: - Requests

    private func call<Params: Encodable, Value: Decodable>(
        _ method: String, _ params: Params, timeout: Duration? = nil
    ) async throws -> Value {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        let message: Data
        do {
            message = try JSONEncoder().encode(Request(id: id, method: method, params: params))
        } catch {
            throw ServiceError.invalidGuestRequest(String(describing: error))
        }
        guard message.count <= Self.maximumMessage else {
            throw ServiceError.invalidGuestRequest("The request is larger than \(Self.maximumMessage) bytes.")
        }
        let limit = timeout ?? replyTimeout
        let deadline = Task { [weak self] in
            try await Task.sleep(for: limit)
            self?.fail(id, with: ServiceError.guestAgentUnavailable("The agent did not answer within \(limit)."))
        }
        defer { deadline.cancel() }

        let reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let closure = state.withLock { state in
                    if state.closure == nil {
                        state.pending[id] = continuation
                    }
                    return state.closure
                }
                if let closure {
                    continuation.resume(throwing: closure)
                    return
                }
                send(message)
            }
        } onCancel: {
            fail(id, with: CancellationError())
        }
        return try decodeResult(of: reply)
    }

    private func send(_ message: Data) {
        var frame = Data(capacity: 4 + message.count)
        withUnsafeBytes(of: UInt32(message.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(message)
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
        let messages: [Data]
        do {
            messages = try state.withLock { state in
                state.buffer.append(data)
                return try Self.takeMessages(from: &state.buffer)
            }
        } catch {
            return close(because: .guestAgentUnavailable(String(describing: error)))
        }
        for message in messages {
            guard let id = try? JSONDecoder().decode(ReplyID.self, from: message).id,
                let continuation = state.withLock({ $0.pending.removeValue(forKey: id) })
            else {
                // A reply to a request that timed out lands here too; the connection cannot be trusted after it.
                return close(because: .guestAgentUnavailable("The agent sent a message that answers no request."))
            }
            continuation.resume(returning: message)
        }
    }

    static func takeMessages(from buffer: inout Data) throws -> [Data] {
        var messages: [Data] = []
        var start = buffer.startIndex
        while buffer.endIndex - start >= 4 {
            let length = buffer[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
            guard (1...maximumMessage).contains(length) else {
                throw GuestAgentProtocolError("The agent sent a message of \(length) bytes.")
            }
            guard buffer.endIndex - start - 4 >= length else { break }
            messages.append(Data(buffer[start + 4..<start + 4 + length]))
            start += 4 + length
        }
        buffer = Data(buffer[start...])
        return messages
    }

    private func fail(_ id: Int, with error: any Error) {
        state.withLock { $0.pending.removeValue(forKey: id) }?.resume(throwing: error)
    }

    private func violation(_ reason: String) -> ServiceError {
        let error = ServiceError.guestAgentUnavailable(reason)
        close(because: error)
        return error
    }

    private func close(because reason: ServiceError) {
        let pending: [CheckedContinuation<Data, any Error>]? = state.withLock { state in
            guard state.closure == nil else { return nil }
            state.closure = reason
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

    let code: Int
    let message: String
}

private struct Empty: Codable {}

private struct HelloParams: Encodable {
    let version: Int
}

private struct Hello: Decodable {
    let version: Int
}

private struct ExecParams: Encodable {
    let argv: [String]
    let env: [String: String]
    let cwd: String?
    let user: String?
    let stdin: Data?
    let timeoutMs: Int64
    let outputLimit: Int
}

private struct ExecOutcome: Decodable {
    let exitCode: Int32?
    let signal: Int32?
    let stdout: Data
    let stderr: Data
    let stdoutTruncated: Bool
    let stderrTruncated: Bool
    let timedOut: Bool
}

private struct ReadParams: Encodable {
    let path: String
    let offset: UInt64
    let length: Int
}

private struct Chunk: Decodable {
    let data: Data
    let eof: Bool
}

private struct WriteParams: Encodable {
    let path: String
    let offset: UInt64
    let data: Data
    let truncate: Bool
    let mode: UInt16?
    let owner: String?
}

private struct ClockParams: Encodable {
    let seconds: Int64
    let nanoseconds: UInt32
}
