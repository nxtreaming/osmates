import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The worker's end of an input connection (ADR-0175): a new connection to the agent's port, `hello` on protocol 2 and
// `input/open`, after whose answer it carries 8-byte Linux input events both ways. Anything the agent sends but its
// keyboard's lights, each change ended by SYN_REPORT, closes the connection, and `lights` ends with why.
public final class GuestInputConnection: Sendable {
    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case violation(String)
        case closed

        public var description: String {
            switch self {
            case .violation(let reason): "the input connection broke its protocol: \(reason)"
            case .closed: "the input connection closed"
            }
        }
    }

    private enum Phase {
        case greeting
        case opening
        case carrying
        case ended
    }

    private struct State {
        var phase = Phase.greeting
        var agentBuffer = Data()
        var reader = GuestInputLights()
        var answer: CheckedContinuation<Void, any Error>?
    }

    public let lights: AsyncThrowingStream<Set<UInt16>, any Error>
    private let continuation: AsyncThrowingStream<Set<UInt16>, any Error>.Continuation
    private let connection: FileHandle
    private let state = Mutex(State())
    private let writes = DispatchQueue(label: "com.osmates.OSMates.guest-input.writes", qos: .userInteractive)

    private init(connection: FileHandle) {
        self.connection = connection
        (lights, continuation) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(8))
    }

    // Says hello and opens the input; throws `GuestInputOpenFailure` for an agent without the method or with a reason.
    public static func open(over connection: FileHandle, replyTimeout: Duration = .seconds(5)) async throws
        -> GuestInputConnection
    {
        var on: Int32 = 1
        guard
            setsockopt(
                connection.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else {
            try? connection.close()
            throw Failure.closed
        }
        let input = GuestInputConnection(connection: connection)
        connection.readabilityHandler = { [weak input] handle in
            let data = handle.availableData
            guard let input else { return }
            if data.isEmpty {
                input.end(.closed)
            } else {
                input.receive(data)
            }
        }
        do {
            try await input.ask(id: 1, method: "hello", params: #"{"version":2}"#, within: replyTimeout)
            try await input.ask(id: 2, method: "input/open", params: "{}", within: replyTimeout)
        } catch {
            input.end(error as? Failure ?? .closed)
            throw error
        }
        return input
    }

    public func send(_ events: [LinuxInputEvent]) throws {
        guard state.withLock({ $0.phase == .carrying }) else { throw Failure.closed }
        write(Data(events.flatMap(\.bytes)))
    }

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
        var changes: [Set<UInt16>] = []
        var failure: Failure?
        var answered: (CheckedContinuation<Void, any Error>, Result<Void, GuestInputOpenFailure>)?
        state.withLock { state in
            switch state.phase {
            case .ended:
                return
            case .greeting, .opening:
                state.agentBuffer.append(data)
                let first: GuestAgentChannel.Message?
                do {
                    first = try GuestScreenCapture.takeFirst(from: &state.agentBuffer)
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
                let outcome: Result<Void, GuestInputOpenFailure> =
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
                guard case .success = outcome else { return }
                guard state.phase == .opening else {
                    state.phase = .opening
                    return
                }
                state.phase = .carrying
                // Bytes after the answer are already input events.
                let rest = state.agentBuffer
                state.agentBuffer = Data()
                failure = Self.read(rest, with: &state.reader, into: &changes)
            case .carrying:
                failure = Self.read(data, with: &state.reader, into: &changes)
            }
        }
        switch answered {
        case (let answer, .success)?: answer.resume()
        case (let answer, .failure(let failure))?: answer.resume(throwing: failure)
        case nil: break
        }
        for change in changes {
            continuation.yield(change)
        }
        if let failure {
            end(failure)
        }
    }

    private static func read(_ data: Data, with reader: inout GuestInputLights, into changes: inout [Set<UInt16>])
        -> Failure?
    {
        do {
            changes += try reader.read(data)
            return nil
        } catch {
            return .violation(error.description)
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

extension GuestInputConnection: GuestInputChannel {}

// The keyboard's lights as the agent reports them: whole 8-byte events, each EV_LED of a light Linux numbers, on or
// off, and a SYN_REPORT after each change, which gives the lights then on. A part of an event waits for its rest.
public struct GuestInputLights: Sendable {
    public struct Violation: Error, Hashable, Sendable, CustomStringConvertible {
        public let description: String
    }

    private var partial: [UInt8] = []
    private var lit: Set<UInt16> = []
    private var changed = false

    public init() {}

    public mutating func read(_ data: Data) throws(Violation) -> [Set<UInt16>] {
        var changes: [Set<UInt16>] = []
        var bytes = partial
        bytes.append(contentsOf: data)
        let whole = bytes.count / LinuxInputEvent.size * LinuxInputEvent.size
        for start in stride(from: 0, to: whole, by: LinuxInputEvent.size) {
            guard let event = LinuxInputEvent(bytes[start..<start + LinuxInputEvent.size]) else { continue }
            switch (event.type, event.code, event.value) {
            case (LinuxInputEvent.ledType, 0...LinuxInputDevices.ledMaximum, 0):
                lit.remove(event.code)
                changed = true
            case (LinuxInputEvent.ledType, 0...LinuxInputDevices.ledMaximum, 1):
                lit.insert(event.code)
                changed = true
            case (LinuxInputEvent.synchronization, 0, 0):
                guard changed else { throw Violation(description: "a report without a change of the lights") }
                changes.append(lit)
                changed = false
            default:
                throw Violation(description: "an event that isn't a light's: \(event)")
            }
        }
        partial = Array(bytes[whole...])
        return changes
    }
}
