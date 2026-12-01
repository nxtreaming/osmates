import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// What every build of the agent keeps from the first release on (ADR-0040): the frame and the JSON-RPC envelope of
// ADR-0032, hello with the agent's identity, and update/write and update/apply. osmates-agent/tests/fixtures/
// bootstrap.json holds these messages, which GuestAgentChannelTests and the agent's own tests read.
// The guest is untrusted: a bad reply closes the connection, and every request has a deadline on the guest's clock.
public final class GuestAgentChannel: GuestAgentUpdater {
    // Only root can listen on a vsock port below 1024 in a Linux or macOS guest.
    public static let port: UInt32 = 1023
    // The account's set-up agent of a macOS creation (ADR-0080).
    public static let setUpPort: UInt32 = 1024
    // A message's JSON and the bytes it carries, each at most this long.
    public static let maximumMessage = 1 << 20
    // A chunk of an update at most this long; agents of every build refuse more.
    static let maximumChunk = 512 * 1024
    // The agent cuts the reason of a failed update at 1 KiB; one much longer is not the agent's.
    static let maximumReason = 4096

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
        // When the agent last sent a message, a reply to a request given up on included (ADR-0071).
        var lastHeard: SuspendingClock.Instant?
    }

    private let connection: FileHandle
    private let replyTimeout: Duration
    private let frozenTime: @Sendable () -> Duration
    private let clock: any Clock<Duration>
    private let state = Mutex(State())
    private let writes = DispatchQueue(label: "com.osmates.OSMates.guest-agent.writes")

    private init(
        connection: FileHandle, replyTimeout: Duration, frozenTime: @escaping @Sendable () -> Duration,
        clock: any Clock<Duration>
    ) {
        self.connection = connection
        self.replyTimeout = replyTimeout
        self.frozenTime = frozenTime
        self.clock = clock
    }

    static func open(
        over connection: FileHandle, replyTimeout: Duration,
        frozenTime: @escaping @Sendable () -> Duration = { .zero }, clock: any Clock<Duration> = SuspendingClock()
    ) throws -> GuestAgentChannel {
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
        let channel = GuestAgentChannel(
            connection: connection, replyTimeout: replyTimeout, frozenTime: frozenTime, clock: clock)
        connection.readabilityHandler = { [weak channel] handle in
            channel?.receive(handle.availableData)
        }
        return channel
    }

    deinit {
        close(because: .guestAgentUnavailable("The connection was closed."))
    }

    public var isConnected: Bool {
        state.withLock { $0.closure == nil }
    }

    var lastHeard: SuspendingClock.Instant? {
        state.withLock { $0.lastHeard }
    }

    public func close() {
        close(because: .guestAgentUnavailable("The connection was closed."))
    }

    // MARK: - Hello

    // Whether the agent serves `version`, and who it is either way.
    func hello(version: Int) async throws -> (identity: GuestAgentIdentity, servesVersion: Bool) {
        let reply = try await request("hello", HelloParams(version: version))
        guard reply.data.isEmpty else { throw violation("The agent sent bytes with its hello.") }
        let hello: HelloReply
        do {
            hello = try JSONDecoder().decode(HelloReply.self, from: reply.json)
        } catch {
            throw violation("The agent's hello does not fit the protocol: \(error)")
        }
        if let result = hello.result {
            guard result.version == version else {
                throw violation("The agent answered with protocol version \(result.version).")
            }
            return (try validated(result.identity), true)
        }
        guard let error = hello.error else { throw violation("The agent sent a hello with no result.") }
        guard error.code == RPCError.unsupportedVersion else {
            let message = Self.agentMessage(error.message)
            close(because: .guestAgentUnavailable(message))
            throw ServiceError.guestAgentUnavailable(message)
        }
        guard let identity = error.data?.identity else { throw violation("The agent did not say who it is.") }
        return (try validated(identity), false)
    }

    private func validated(_ message: IdentityMessage) throws -> GuestAgentIdentity {
        let system: GuestOperatingSystem
        switch message.os {
        case "linux": system = .linux
        case "macos": system = .macOS
        case "windows": system = .windows
        default: throw violation("The agent runs in a system the host does not know.")
        }
        do {
            var failedUpdate: GuestAgentFailedUpdate?
            if let failed = message.failedUpdate {
                guard failed.reason.utf8.count <= Self.maximumReason else {
                    throw violation("The agent sent a reason longer than \(Self.maximumReason) bytes.")
                }
                failedUpdate = GuestAgentFailedUpdate(build: try GuestAgentBuild(failed.build), reason: failed.reason)
            }
            let identity = GuestAgentIdentity(
                version: message.version, build: try GuestAgentBuild(message.build), system: system,
                architecture: message.arch, failedUpdate: failedUpdate)
            try identity.validate()
            return identity
        } catch let error as GuestAgentIdentityError {
            throw violation(error.description)
        }
    }

    // MARK: - Updates

    // A chunk at a time, each after the agent has taken the one before.
    public func send(_ package: GuestAgentPackage) async throws {
        let payload = package.payload
        guard payload.count <= GuestAgentPackage.maximumPayload else {
            throw ServiceError.invalidGuestRequest("An update is at most \(GuestAgentPackage.maximumPayload) bytes.")
        }
        var offset = 0
        repeat {
            let end = min(offset + Self.maximumChunk, payload.count)
            let _: Empty = try await call(
                "update/write", WriteParams(offset: offset), data: Data(payload[offset..<end]))
            offset = end
        } while offset < payload.count
    }

    // The agent flushes and checks what it took, which may take a while in a busy guest.
    public func apply(_ package: GuestAgentPackage) async throws {
        let params = ApplyParams(
            size: package.payload.count, sha256: package.payloadSHA256, build: package.agentBuild.hex)
        let _: Empty = try await call("update/apply", params, timeout: .seconds(60))
    }

    // MARK: - Requests

    // A request whose answer carries no bytes.
    func call<Params: Encodable, Value: Decodable>(
        _ method: String, _ params: Params, data: Data = Data(), timeout: Duration? = nil
    ) async throws -> Value {
        let (value, bytes): (Value, Data) = try await exchange(method, params, data: data, timeout: timeout)
        guard bytes.isEmpty else { throw violation("The agent sent bytes that \(method) does not answer with.") }
        return value
    }

    func exchange<Params: Encodable, Value: Decodable>(
        _ method: String, _ params: Params, data: Data = Data(), timeout: Duration? = nil
    ) async throws -> (Value, Data) {
        let reply = try await request(method, params, data: data, timeout: timeout)
        return (try decodeResult(of: reply.json), reply.data)
    }

    private func request<Params: Encodable>(
        _ method: String, _ params: Params, data: Data = Data(), timeout: Duration? = nil
    ) async throws -> Message {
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
        // A machine waiting for disk space holds its guest for minutes (ADR-0046), and a request in flight waits; the
        // Mac's sleep and a hold for it stand the deadline still too (ADR-0109).
        let deadline = Task { [weak self, frozenTime, clock] in
            try await Self.waitOut(limit, on: clock, frozenTime: frozenTime)
            self?.abandon(
                id, with: ServiceError.guestAgentUnavailable("The agent did not answer \(method) within \(limit)."))
        }
        defer { deadline.cancel() }

        return try await withTaskCancellationHandler {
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
    }

    // On the wire: the JSON's length and the bytes' length as big-endian 32-bit numbers, the JSON, the bytes.
    static func frame(_ message: Message) -> Data {
        var frame = Data(capacity: 8 + message.json.count + message.data.count)
        for length in [message.json.count, message.data.count] {
            withUnsafeBytes(of: UInt32(length).bigEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(message.json)
        frame.append(message.data)
        return frame
    }

    private func send(_ message: Message) {
        let frame = Self.frame(message)
        writes.async { [connection, frame] in
            do {
                try connection.write(contentsOf: frame)
            } catch {
                self.close(because: .guestAgentUnavailable("The request could not be sent: \(error)"))
            }
        }
    }

    // An agent's message reaches terminals and models, so its control and hidden characters are escaped, and cut.
    static func agentMessage(_ message: String) -> String {
        GuestText.cut(GuestText.escaped(message), maximumBytes: GuestText.maximumLength).text
    }

    static func isAccountName(_ name: String) -> Bool {
        (1...256).contains(name.utf8.count)
            && !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    private func decodeResult<Value: Decodable>(of reply: Data) throws -> Value {
        let decoded: Reply<Value>
        do {
            decoded = try JSONDecoder().decode(Reply<Value>.self, from: reply)
        } catch {
            throw violation("The agent sent a reply that does not fit its request: \(error)")
        }
        if let error = decoded.error {
            let message = Self.agentMessage(error.message)
            switch error.code {
            case RPCError.helloRequired, RPCError.unsupportedVersion:
                throw ServiceError.guestAgentUnavailable(message)
            case RPCError.busy:
                throw ServiceError.guestAgentBusy(message)
            case RPCError.noSuchProcess:
                throw ServiceError.noSuchGuestProcess(message)
            case RPCError.outputDiscarded:
                throw ServiceError.guestOutputDiscarded(available: error.data?.available ?? 0)
            case RPCError.inputClosed:
                throw ServiceError.guestInputClosed
            case RPCError.unavailable:
                throw ServiceError.guestFeatureUnavailable(message)
            case RPCError.clipboardChanged:
                throw ServiceError.clipboardChanged
            case RPCError.notSignedIn:
                let user = error.data?.user
                guard user.map(Self.isAccountName) != false else {
                    throw violation("The agent named a user at the screen that is not 1 to 256 printable characters.")
                }
                if let prompt = error.data?.prompt {
                    guard prompt == "elevation", let user else {
                        throw violation("The agent named a prompt \(GuestText.quoted(prompt)) at the screen.")
                    }
                    throw ServiceError.guestPromptShows(machine: nil, user: user)
                }
                if error.data?.locked == true {
                    guard let user else { throw violation("The agent reported a locked screen without its user.") }
                    throw ServiceError.guestScreenLocked(machine: nil, user: user)
                }
                let loginScreen = error.data?.loginScreen == true
                guard !loginScreen || user == nil else {
                    throw violation("The agent named a user at a login screen.")
                }
                throw ServiceError.guestNotSignedIn(
                    machine: nil, atScreen: user, reason: message, loginScreen: loginScreen)
            case RPCError.stale:
                guard let ref = error.data?.ref, AccessibilityElement.isRef(ref), let reason = error.data?.reason else {
                    throw violation("The agent named a stale element without its ref or the reason.")
                }
                throw ServiceError.staleElement(ref: ref, reason: GuestText.escaped(GuestText.printable(reason)))
            case RPCError.permission:
                guard error.dataNames == ["permission"], error.data?.permission == "accessibility" else {
                    throw violation("The agent named a missing permission other than accessibility.")
                }
                throw ServiceError.guestAccessibilityNotAllowed(nil)
            case RPCError.connectFailed:
                guard let reason = error.data?.reason.flatMap(GuestConnectFailure.init(rawValue:)) else {
                    throw violation("The agent named no reason for a connection that failed.")
                }
                throw ServiceError.guestConnectFailed(reason, GuestText.capped(message))
            case RPCError.noSuchTunnel:
                throw ServiceError.noSuchGuestTunnel(GuestText.capped(message))
            default:
                throw ServiceError.guestRequestFailed(message)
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
                let messages = try Self.takeMessages(from: &state.buffer)
                if !messages.isEmpty {
                    state.lastHeard = .now
                }
                return messages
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

    // Returns once `limit` of the clock passed with the guest running.
    private static func waitOut<C: Clock>(
        _ limit: Duration, on clock: C, frozenTime: @Sendable () -> Duration
    ) async throws where C.Duration == Duration {
        let start = clock.now
        let frozen = frozenTime()
        var lastFrozen = frozen
        var remaining = limit
        repeat {
            try await clock.sleep(for: remaining)
            let nowFrozen = frozenTime()
            remaining = limit - (start.duration(to: clock.now) - (nowFrozen - frozen))
            // The deadline stands still with the guest, so the next look waits a while.
            if nowFrozen > lastFrozen {
                remaining = max(remaining, min(limit, .seconds(1)))
            }
            lastFrozen = nowFrozen
        } while remaining > .zero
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

    func violation(_ reason: String) -> ServiceError {
        let error = ServiceError.guestAgentUnavailable(reason)
        close(because: error)
        return error
    }

    func close(because reason: ServiceError) {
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
    static let busy = -32003
    static let noSuchProcess = -32004
    static let outputDiscarded = -32005
    static let inputClosed = -32006
    static let unavailable = -32007
    static let notSignedIn = -32008
    static let clipboardChanged = -32009
    static let stale = -32010
    static let permission = -32011
    static let connectFailed = -32012
    static let noSuchTunnel = -32013

    struct Details: Decodable {
        var available: UInt64?
        var user: String?
        var locked: Bool?
        var prompt: String?
        var loginScreen: Bool?
        var ref: String?
        var reason: String?
        var permission: String?
    }

    let code: Int
    let message: String
    let data: Details?
    // The names in `data`, which Details alone does not tell from names it does not know.
    let dataNames: Set<String>

    private enum CodingKeys: String, CodingKey {
        case code, message, data
    }

    private struct Name: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            nil
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decode(Int.self, forKey: .code)
        message = try container.decode(String.self, forKey: .message)
        data = try container.decodeIfPresent(Details.self, forKey: .data)
        let names = data == nil ? nil : try container.nestedContainer(keyedBy: Name.self, forKey: .data).allKeys
        dataNames = Set(names?.map(\.stringValue) ?? [])
    }
}

struct Empty: Codable {}

private struct HelloParams: Encodable {
    let version: Int
}

private struct HelloReply: Decodable {
    struct Result: Decodable {
        let version: Int
        let identity: IdentityMessage
    }

    struct Error: Decodable {
        struct Details: Decodable {
            let identity: IdentityMessage?
        }

        let code: Int
        let message: String
        let data: Details?
    }

    let result: Result?
    let error: Error?
}

private struct IdentityMessage: Decodable {
    struct FailedUpdate: Decodable {
        let build: String
        let reason: String
    }

    let version: String
    let build: String
    let os: String
    let arch: String
    let failedUpdate: FailedUpdate?
}

private struct WriteParams: Encodable {
    let offset: Int
}

private struct ApplyParams: Encodable {
    let size: Int
    let sha256: String
    let build: String
}
