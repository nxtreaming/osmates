import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The guest agent's DNS connections as a test drives them: each open takes the next planned outcome, a new channel
// once none is left.
public final class FakeGuestDNS: Sendable {
    public enum Outcome: Sendable {
        case channel
        case refused(GuestDNSOpenFailure)
        case unreachable
    }

    private struct State {
        var planned: [Outcome] = []
        var opens = 0
        var channels: [FakeGuestDNSChannel] = []
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    public init() {}

    public func plan(_ outcomes: [Outcome]) {
        state.withLock { $0.planned += outcomes }
    }

    public var opens: Int {
        state.withLock { $0.opens }
    }

    public var channels: [FakeGuestDNSChannel] {
        state.withLock { $0.channels }
    }

    // Returns once `count` channels opened.
    public func waitForChannels(_ count: Int) async {
        while state.withLock({ $0.channels.count }) < count {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> Bool in
                    guard state.channels.count < count else { return true }
                    state.waiters.append(continuation)
                    return false
                }
                if ready { continuation.resume() }
            }
        }
    }

    func open() throws -> FakeGuestDNSChannel {
        let (outcome, waiters, channel) = state.withLock {
            state -> (Outcome, [CheckedContinuation<Void, Never>], FakeGuestDNSChannel?) in
            state.opens += 1
            let outcome = state.planned.isEmpty ? .channel : state.planned.removeFirst()
            guard case .channel = outcome else { return (outcome, [], nil) }
            let channel = FakeGuestDNSChannel()
            state.channels.append(channel)
            defer { state.waiters = [] }
            return (outcome, state.waiters, channel)
        }
        for waiter in waiters { waiter.resume() }
        switch outcome {
        case .channel: return channel ?? FakeGuestDNSChannel()
        case .refused(let failure): throw failure
        case .unreachable: throw FakeGuestDNSError.unreachable
        }
    }
}

public enum FakeGuestDNSError: Error, Sendable {
    case unreachable
    case closed
}

// One connection: a test sends the guest's queries and reads what the runner answered and which search domains it set.
public final class FakeGuestDNSChannel: GuestDNSChannel {
    private struct State {
        var answers: [(query: GuestDNSQuery, message: [UInt8])] = []
        var domains: [[String]] = []
        var closed = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    public let queries: AsyncThrowingStream<GuestDNSQuery, any Error>
    private let continuation: AsyncThrowingStream<GuestDNSQuery, any Error>.Continuation
    private let state = Mutex(State())

    public init() {
        (queries, continuation) = AsyncThrowingStream.makeStream()
    }

    public func ask(_ query: GuestDNSQuery) {
        continuation.yield(query)
    }

    // The agent closed the connection, or broke its protocol.
    public func end(throwing failure: (any Error)? = nil) {
        continuation.finish(throwing: failure)
    }

    public var answers: [(query: GuestDNSQuery, message: [UInt8])] {
        state.withLock { $0.answers }
    }

    public var domains: [[String]] {
        state.withLock { $0.domains }
    }

    public var isClosed: Bool {
        state.withLock { $0.closed }
    }

    // Returns once `count` answers or search domain changes came, together.
    public func waitForWrites(_ count: Int) async {
        while state.withLock({ $0.answers.count + $0.domains.count }) < count {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> Bool in
                    guard state.answers.count + state.domains.count < count else { return true }
                    state.waiters.append(continuation)
                    return false
                }
                if ready { continuation.resume() }
            }
        }
    }

    public func answer(_ query: GuestDNSQuery, with message: [UInt8]) throws {
        try write { $0.answers.append((query, message)) }
    }

    public func setSearchDomains(_ domains: [String]) throws {
        try write { $0.domains.append(domains) }
    }

    public func close() {
        let waiters = state.withLock { state in
            state.closed = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
        continuation.finish()
    }

    private func write(_ change: (inout State) -> Void) throws {
        let waiters = try state.withLock { state throws -> [CheckedContinuation<Void, Never>] in
            guard !state.closed else { throw FakeGuestDNSError.closed }
            change(&state)
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}
