import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The guest agent's input connection: what was sent, each group with when, and lights the test reports.
public final class FakeGuestInputChannel: GuestInputChannel, Sendable {
    public struct Sent: Sendable {
        public let events: [LinuxInputEvent]
        public let at: ContinuousClock.Instant
    }

    public struct Closed: Error, Hashable, Sendable {}

    public let lights: AsyncThrowingStream<Set<UInt16>, any Error>
    private let continuation: AsyncThrowingStream<Set<UInt16>, any Error>.Continuation
    private let state = Mutex<(sent: [Sent], closed: Bool)>(([], false))

    public init() {
        (lights, continuation) = AsyncThrowingStream.makeStream()
    }

    public func send(_ events: [LinuxInputEvent]) throws {
        try state.withLock { state in
            guard !state.closed else { throw Closed() }
            state.sent.append(Sent(events: events, at: .now))
        }
    }

    public func close() {
        state.withLock { $0.closed = true }
        continuation.finish()
    }

    public var isClosed: Bool { state.withLock { $0.closed } }

    public var sent: [Sent] { state.withLock { $0.sent } }

    public var events: [LinuxInputEvent] { sent.flatMap(\.events) }

    // Each group without its SYN_REPORT, which every group of the devices' ends with.
    public var groups: [[LinuxInputEvent]] {
        sent.map { $0.events.last == .report ? Array($0.events.dropLast()) : $0.events }
    }

    public func report(_ lit: Set<UInt16>) {
        continuation.yield(lit)
    }

    public func fail(_ error: any Error) {
        state.withLock { $0.closed = true }
        continuation.finish(throwing: error)
    }

    public func forget() {
        state.withLock { $0.sent = [] }
    }
}
