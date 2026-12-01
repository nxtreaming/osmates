import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The worker's end of a capture connection (ADR-0174): a new connection to the agent's port, `hello` on protocol 2 and
// `capture/open`, after whose answer it reads capture messages through `CaptureStream`. Credits and full requests go
// the other way. Anything the stream doesn't take closes the connection, and `events` ends with why.
public final class GuestScreenCapture: Sendable {
    public struct Settings: Hashable, Sendable {
        public var interval: Duration
        public var formats: Set<CapturePixelFormat>
        // The encode cap a source that scales fits its mode into.
        public var maximumPixels: Int

        public init(
            interval: Duration = .milliseconds(33), formats: Set<CapturePixelFormat> = [.bgra, .yuv420v],
            maximumPixels: Int = 5_184_000
        ) {
            self.interval = interval
            self.formats = formats
            self.maximumPixels = maximumPixels
        }

        // A 0.1.0 agent refuses capture/open without `formats`, which this build's agent ignores.
        var openParameters: String {
            let formats = formats.map { #""\#($0.name)""# }.sorted().joined(separator: ",")
            let interval = Int(interval / .milliseconds(1))
            return #"{"interval_ms":\#(interval),"formats":[\#(formats)],"max_pixels":\#(maximumPixels)}"#
        }
    }

    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        // An agent that doesn't serve the method, which updates itself to this build.
        case agentTooOld
        case refused(String)
        case violation(String)
        case closed

        public var description: String {
            switch self {
            case .agentTooOld: "the guest agent doesn't capture its screen"
            case .refused(let reason): "the guest agent refused the capture: \(reason)"
            case .violation(let reason): "the capture connection broke its protocol: \(reason)"
            case .closed: "the capture connection closed"
            }
        }
    }

    private enum Phase {
        case greeting
        case opening
        case capturing
        case ended
    }

    private struct State {
        var phase = Phase.greeting
        var agentBuffer = Data()
        var reader = CaptureMessageReader()
        var stream: CaptureStream
        var answer: CheckedContinuation<Void, any Error>?
    }

    public let events: AsyncThrowingStream<CaptureEvent, any Error>
    private let continuation: AsyncThrowingStream<CaptureEvent, any Error>.Continuation
    private let connection: FileHandle
    private let settings: Settings
    private let state: Mutex<State>
    private let writes = DispatchQueue(label: "com.osmates.OSMates.guest-capture.writes")

    private init(connection: FileHandle, settings: Settings) {
        self.connection = connection
        self.settings = settings
        state = Mutex(State(stream: CaptureStream(formats: settings.formats, maximumPixels: settings.maximumPixels)))
        (events, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .unbounded)
    }

    // Says hello and opens the capture; throws `agentTooOld` for an agent without the method.
    public static func open(
        over connection: FileHandle, settings: Settings = Settings(), replyTimeout: Duration = .seconds(5)
    ) async throws -> GuestScreenCapture {
        var on: Int32 = 1
        guard
            setsockopt(
                connection.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else {
            try? connection.close()
            throw Failure.closed
        }
        let capture = GuestScreenCapture(connection: connection, settings: settings)
        connection.readabilityHandler = { [weak capture] handle in
            let data = handle.availableData
            guard let capture else { return }
            if data.isEmpty {
                capture.end(.closed)
            } else {
                capture.receive(data)
            }
        }
        do {
            try await capture.ask(id: 1, method: "hello", params: #"{"version":2}"#, within: replyTimeout)
            try await capture.ask(id: 2, method: "capture/open", params: settings.openParameters, within: replyTimeout)
        } catch {
            capture.end(error as? Failure ?? .closed)
            throw error
        }
        return capture
    }

    // At most 2 out at once, as the stream holds them.
    public func give(_ credits: Int) throws {
        let given = state.withLock { $0.phase == .capturing && $0.stream.give(credits) }
        guard given else { throw Failure.violation("more credits than may be out") }
        write(CaptureMessage.want(credits: credits).encoded)
    }

    // Everything at the next credit, under a new token, which the full frame's end carries back.
    @discardableResult
    public func askFull() -> UInt64 {
        let token = state.withLock { $0.stream.askFull() }
        write(CaptureMessage.full(token: token).encoded)
        return token
    }

    public var credits: Int { state.withLock { $0.stream.credits } }

    public func close() {
        end(.closed)
    }

    // MARK: - The two requests before the switch

    private func ask(id: Int, method: String, params: String, within limit: Duration) async throws {
        let json = Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#.utf8)
        let timeout = Task { [weak self] in
            try await Task.sleep(for: limit)
            self?.end(.violation("the agent didn't answer \(method) in time"))
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { (answer: CheckedContinuation<Void, any Error>) in
            let ended = state.withLock { state -> Bool in
                guard state.phase != .ended else { return true }
                state.answer = answer
                return false
            }
            if ended {
                answer.resume(throwing: Failure.closed)
                return
            }
            write(GuestAgentChannel.frame(GuestAgentChannel.Message(json: json)))
        }
    }

    private struct Reply: Decodable {
        struct Error: Decodable {
            let code: Int
            let message: String
        }

        let id: Int?
        let result: AnyResult?
        let error: Error?
    }

    // Any JSON value; only its presence matters.
    private struct AnyResult: Decodable {
        init(from decoder: any Decoder) throws {}
    }

    // MARK: - Reading

    private func receive(_ data: Data) {
        var events: [CaptureEvent] = []
        var failure: Failure?
        var answered: (CheckedContinuation<Void, any Error>, Result<Void, Failure>)?
        state.withLock { state in
            switch state.phase {
            case .ended:
                return
            case .greeting, .opening:
                state.agentBuffer.append(data)
                let first: GuestAgentChannel.Message?
                do {
                    first = try Self.takeFirst(from: &state.agentBuffer)
                } catch {
                    failure = .violation("the agent's answer isn't a frame")
                    return
                }
                guard let message = first else { return }
                guard message.data.isEmpty, state.phase == .opening || state.agentBuffer.isEmpty,
                    let reply = try? JSONDecoder().decode(Reply.self, from: message.json),
                    reply.id == (state.phase == .greeting ? 1 : 2)
                else {
                    failure = .violation("the agent answered what wasn't asked")
                    return
                }
                let outcome: Result<Void, Failure> =
                    if reply.result != nil {
                        .success(())
                    } else if let error = reply.error, error.code == -32601 || error.code == -32002 {
                        .failure(.agentTooOld)
                    } else {
                        .failure(.refused(GuestAgentChannel.agentMessage(reply.error?.message ?? "no answer")))
                    }
                if let answer = state.answer {
                    answered = (answer, outcome)
                    state.answer = nil
                }
                if case .success = outcome {
                    if state.phase == .opening {
                        state.phase = .capturing
                        // Bytes after the answer are already capture messages.
                        state.reader.append(state.agentBuffer)
                        state.agentBuffer = Data()
                        failure = Self.drain(&state, into: &events)
                    } else {
                        state.phase = .opening
                    }
                }
            case .capturing:
                state.reader.append(data)
                failure = Self.drain(&state, into: &events)
            }
        }
        switch answered {
        case (let answer, .success)?: answer.resume()
        case (let answer, .failure(let failure))?: answer.resume(throwing: failure)
        case nil: break
        }
        for event in events {
            continuation.yield(event)
        }
        if let failure {
            end(failure)
        }
    }

    // One frame of the agent protocol; what follows the open's answer is already capture messages.
    static func takeFirst(from buffer: inout Data) throws -> GuestAgentChannel.Message? {
        guard buffer.count >= 8 else { return nil }
        let start = buffer.startIndex
        let json = buffer[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
        let data = buffer[start + 4..<start + 8].reduce(0) { $0 << 8 | Int($1) }
        guard (1...GuestAgentChannel.maximumMessage).contains(json), data <= GuestAgentChannel.maximumMessage else {
            throw GuestAgentProtocolError("The agent sent a message of \(json) and \(data) bytes.")
        }
        guard buffer.count - 8 >= json + data else { return nil }
        let body = start + 8
        let message = GuestAgentChannel.Message(
            json: Data(buffer[body..<body + json]), data: Data(buffer[body + json..<body + json + data]))
        buffer = Data(buffer[(body + json + data)...])
        return message
    }

    private static func drain(_ state: inout State, into events: inout [CaptureEvent]) -> Failure? {
        do {
            while let message = try state.reader.next() {
                events.append(try state.stream.take(message))
            }
            return nil
        } catch let violation as CaptureViolation {
            return .violation(violation.description)
        } catch {
            return .violation("a message past its bounds")
        }
    }

    private func write(_ bytes: Data) {
        writes.async { [connection] in
            do {
                try connection.write(contentsOf: bytes)
            } catch {
                self.end(.closed)
            }
        }
    }

    private func end(_ failure: Failure) {
        let answer = state.withLock { state -> CheckedContinuation<Void, any Error>?? in
            guard state.phase != .ended else { return nil }
            state.phase = .ended
            defer { state.answer = nil }
            return .some(state.answer)
        }
        guard let answer else { return }
        answer?.resume(throwing: failure)
        connection.readabilityHandler = nil
        try? connection.close()
        if failure == .closed {
            continuation.finish()
        } else {
            continuation.finish(throwing: failure)
        }
    }
}

extension GuestScreenCapture: CaptureChannel {}
