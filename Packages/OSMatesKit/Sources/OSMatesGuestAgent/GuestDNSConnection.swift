import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The worker's end of a DNS connection (ADR-0015, amended): a new connection to the agent's port, `hello` on protocol
// 2 and `dns/open`, after whose answer it carries the guest's queries in and their answers and the Mac's search
// domains out, in `GuestDNSFrames`. A frame outside them closes the connection, and `queries` ends with why.
public final class GuestDNSConnection: Sendable {
    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case violation(String)
        case closed

        public var description: String {
            switch self {
            case .violation(let reason): "the DNS connection broke its protocol: \(reason)"
            case .closed: "the DNS connection closed"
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
        var frames = GuestDNSFrames()
        var answer: CheckedContinuation<Void, any Error>?
    }

    public let queries: AsyncThrowingStream<GuestDNSQuery, any Error>
    private let continuation: AsyncThrowingStream<GuestDNSQuery, any Error>.Continuation
    private let connection: FileHandle
    private let state = Mutex(State())
    private let writes = DispatchQueue(label: "com.osmates.OSMates.guest-dns.writes", qos: .userInitiated)

    private init(connection: FileHandle) {
        self.connection = connection
        (queries, continuation) = AsyncThrowingStream.makeStream()
    }

    // Says hello and opens the DNS; throws `GuestDNSOpenFailure` for an agent without the method or with a reason.
    public static func open(over connection: FileHandle, replyTimeout: Duration = .seconds(5)) async throws
        -> GuestDNSConnection
    {
        var on: Int32 = 1
        guard
            setsockopt(
                connection.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else {
            try? connection.close()
            throw Failure.closed
        }
        let dns = GuestDNSConnection(connection: connection)
        connection.readabilityHandler = { [weak dns] handle in
            let data = handle.availableData
            guard let dns else { return }
            if data.isEmpty {
                dns.end(.closed)
            } else {
                dns.receive(data)
            }
        }
        do {
            try await dns.ask(id: 1, method: "hello", params: #"{"version":2}"#, within: replyTimeout)
            try await dns.ask(id: 2, method: "dns/open", params: "{}", within: replyTimeout)
        } catch {
            dns.end(error as? Failure ?? .closed)
            throw error
        }
        return dns
    }

    public func answer(_ query: GuestDNSQuery, with message: [UInt8]) throws {
        let frame = try state.withLock { state throws -> [UInt8] in
            guard state.phase == .carrying else { throw Failure.closed }
            return try state.frames.answer(query, with: message)
        }
        write(Data(frame))
    }

    public func setSearchDomains(_ domains: [String]) throws {
        guard state.withLock({ $0.phase == .carrying }) else { throw Failure.closed }
        write(Data(GuestDNSFrames.domains(domains)))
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
        var arrived: [GuestDNSQuery] = []
        var failure: Failure?
        var answered: (CheckedContinuation<Void, any Error>, Result<Void, GuestDNSOpenFailure>)?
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
                let outcome: Result<Void, GuestDNSOpenFailure> =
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
                // Bytes after the answer are already the agent's frames.
                let rest = state.agentBuffer
                state.agentBuffer = Data()
                failure = Self.read(rest, with: &state.frames, into: &arrived)
            case .carrying:
                failure = Self.read(data, with: &state.frames, into: &arrived)
            }
        }
        switch answered {
        case (let answer, .success)?: answer.resume()
        case (let answer, .failure(let failure))?: answer.resume(throwing: failure)
        case nil: break
        }
        for query in arrived {
            continuation.yield(query)
        }
        if let failure {
            end(failure)
        }
    }

    private static func read(_ data: Data, with frames: inout GuestDNSFrames, into arrived: inout [GuestDNSQuery])
        -> Failure?
    {
        do {
            arrived += try frames.read(data)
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

extension GuestDNSConnection: GuestDNSChannel {}

// The DNS connection's frames: a kind, a tag and a length in 7 bytes, then the body. The agent sends queries over UDP
// (kind 1) or TCP (kind 2) of 12 to 4,096 bytes under tags it numbers, at most 128 unanswered, twice what the agent
// keeps, since it gives up on one after 5 seconds; the worker answers each tag once (kind 3), and sends the Mac's
// search domains under tag 0 (kind 4). A tag still waiting, or any other frame, breaks the protocol; a part of a frame
// waits for its rest.
public struct GuestDNSFrames: Sendable {
    public struct Violation: Error, Hashable, Sendable, CustomStringConvertible {
        public let description: String
    }

    public static let header = 7
    static let queryOverUDP: UInt8 = 1
    static let queryOverTCP: UInt8 = 2
    static let answerKind: UInt8 = 3
    static let domainsKind: UInt8 = 4
    public static let smallestMessage = 12
    public static let largestQuery = 4096
    public static let largestAnswer = 65535
    public static let inFlightLimit = 128
    public static let mostDomains = 16
    public static let mostDomainBytes = 1024

    private var partial: [UInt8] = []
    public private(set) var waiting: Set<UInt32> = []

    public init() {}

    public mutating func read(_ data: some Collection<UInt8>) throws(Violation) -> [GuestDNSQuery] {
        partial.append(contentsOf: data)
        var queries: [GuestDNSQuery] = []
        var at = 0
        while partial.count - at >= Self.header {
            let kind = partial[at]
            let tag = partial[(at + 1)..<(at + 5)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let length = Int(partial[at + 5]) << 8 | Int(partial[at + 6])
            guard kind == Self.queryOverUDP || kind == Self.queryOverTCP else {
                throw Violation(description: "a frame of kind \(kind)")
            }
            guard (Self.smallestMessage...Self.largestQuery).contains(length) else {
                throw Violation(description: "a query of \(length) bytes")
            }
            guard !waiting.contains(tag) else { throw Violation(description: "tag \(tag) again before its answer") }
            guard waiting.count < Self.inFlightLimit else {
                throw Violation(description: "more than \(Self.inFlightLimit) queries waiting")
            }
            guard partial.count - at >= Self.header + length else { break }
            let start = at + Self.header
            queries.append(
                GuestDNSQuery(
                    tag: tag, overTCP: kind == Self.queryOverTCP, message: Array(partial[start..<(start + length)])))
            waiting.insert(tag)
            at = start + length
        }
        partial.removeFirst(at)
        return queries
    }

    // A waiting query's answer, which frees its tag; throws for a tag that does not wait, or past a message's size.
    public mutating func answer(_ query: GuestDNSQuery, with message: [UInt8]) throws(Violation) -> [UInt8] {
        guard waiting.remove(query.tag) != nil else {
            throw Violation(description: "no query waits under tag \(query.tag)")
        }
        guard (Self.smallestMessage...Self.largestAnswer).contains(message.count) else {
            throw Violation(description: "an answer of \(message.count) bytes")
        }
        return Self.frame(Self.answerKind, tag: query.tag, body: message)
    }

    // The names that are host names, of letters, digits, hyphens and underscores, at most 16 within 1,024 bytes; the
    // agent refuses any other.
    public static func domains(_ names: [String]) -> [UInt8] {
        var body: [UInt8] = []
        var count = 0
        for name in names where count < mostDomains {
            guard let encoded = encodedName(name), body.count + encoded.count <= mostDomainBytes else { continue }
            body += encoded
            count += 1
        }
        return frame(domainsKind, tag: 0, body: body)
    }

    static func encodedName(_ name: String) -> [UInt8]? {
        let trimmed = name.hasSuffix(".") ? String(name.dropLast()) : name
        let labels = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard !trimmed.isEmpty else { return nil }
        var bytes: [UInt8] = []
        for label in labels {
            let octets = Array(label.utf8)
            guard (1...63).contains(octets.count),
                octets.allSatisfy({ $0.isASCIIAlphanumeric || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") })
            else { return nil }
            bytes.append(UInt8(octets.count))
            bytes += octets
        }
        bytes.append(0)
        return bytes.count <= 255 ? bytes : nil
    }

    static func frame(_ kind: UInt8, tag: UInt32, body: [UInt8]) -> [UInt8] {
        [kind, UInt8(tag >> 24), UInt8(tag >> 16 & 0xFF), UInt8(tag >> 8 & 0xFF), UInt8(tag & 0xFF)]
            + [UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body
    }
}

extension UInt8 {
    fileprivate var isASCIIAlphanumeric: Bool {
        (0x30...0x39).contains(self) || (0x41...0x5A).contains(self) || (0x61...0x7A).contains(self)
    }
}
