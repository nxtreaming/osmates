import Foundation

// A view's frames in flight, counted from before the pool buffer to the viewer's acknowledgment, across its sessions:
// at most 2, none older than 1 second, a replaced session's sent frames still counted. Sequences are given only as a
// current session's output turns a reservation into a sent frame, so they follow the order frames are written
// (ADR-0174).
public struct ViewLedger: Sendable {
    public static let maximumInFlight = 2
    public static let maximumAge = Duration.seconds(1)
    // A pending encode with no output this long replaces its session.
    public static let silentSession = Duration.seconds(2)

    public struct Reservation: Hashable, Sendable {
        public let id: UInt64
        public let generation: UInt64
        public let isDrains: Bool
    }

    public struct Sent: Hashable, Sendable {
        public let sequence: UInt64
        public let generation: UInt64
        public let bytes: Int
        public let isKeyFrame: Bool
        // Nothing of the view was sent and unacknowledged when it was.
        public let wasLone: Bool
        public let isDrains: Bool
        public let reservedAt: Duration
        public let outputAt: Duration
    }

    // What an acknowledgment gives the rate: a sample only for a frame admitted within the 1-second rule.
    public struct Acknowledged: Hashable, Sendable {
        public let sent: Sent
        public let roundTrip: Duration
        public let isSample: Bool
    }

    public enum Problem: Error, Hashable, Sendable {
        // An acknowledgment of anything but the oldest frame sent and not yet acknowledged.
        case notTheOldest
    }

    fileprivate enum State: Hashable, Sendable {
        case pending(Reservation, reservedAt: Duration)
        case sent(Sent)
    }

    private var entries: [State] = []
    private var nextReservation: UInt64 = 1
    private var nextSequence: UInt64 = 1

    public init() {}

    public var inFlight: Int { entries.count }
    public var sentCount: Int { entries.count { if case .sent = $0 { true } else { false } } }
    public var isEmpty: Bool { entries.isEmpty }

    // A reservation, before the pool: only with one free, the oldest entry younger than 1 second, and during a drain
    // only with nothing in flight.
    public mutating func reserve(generation: UInt64, draining: Bool, at now: Duration) -> Reservation? {
        guard entries.count < Self.maximumInFlight, draining ? entries.isEmpty : true else { return nil }
        if let oldest = entries.map(\.reservedAt).min(), now - oldest >= Self.maximumAge { return nil }
        let reservation = Reservation(id: nextReservation, generation: generation, isDrains: draining)
        nextReservation += 1
        entries.append(.pending(reservation, reservedAt: now))
        return reservation
    }

    // A current session's output: the frame gets the view's next sequence. Nil for one released meanwhile or of a
    // replaced session, whose output is never sent.
    public mutating func output(
        of reservation: Reservation, current generation: UInt64, bytes: Int, isKeyFrame: Bool, at now: Duration
    ) -> Sent? {
        guard reservation.generation == generation,
            let index = entries.firstIndex(where: { $0.pendingID == reservation.id }),
            case .pending(_, let reservedAt) = entries[index]
        else { return nil }
        let sent = Sent(
            sequence: nextSequence, generation: generation, bytes: bytes, isKeyFrame: isKeyFrame,
            wasLone: sentCount == 0, isDrains: reservation.isDrains, reservedAt: reservedAt, outputAt: now)
        nextSequence += 1
        entries[index] = .sent(sent)
        return sent
    }

    // A pending frame the encoder dropped, failed or found no buffer for.
    public mutating func release(_ reservation: Reservation) {
        entries.removeAll { $0.pendingID == reservation.id }
    }

    // A new session: the old one's pending frames go, its sent ones stay counted until acknowledged.
    public mutating func replaceSession(below generation: UInt64) {
        entries.removeAll { entry in
            if case .pending(let reservation, _) = entry { reservation.generation < generation } else { false }
        }
    }

    public mutating func acknowledge(_ sequence: UInt64, dropped: Bool, at now: Duration) throws(Problem)
        -> Acknowledged
    {
        let oldest = entries.compactMap(\.sent).min { $0.sequence < $1.sequence }
        guard let oldest, oldest.sequence == sequence,
            let index = entries.firstIndex(where: { $0.sent?.sequence == sequence })
        else { throw .notTheOldest }
        entries.remove(at: index)
        return Acknowledged(
            sent: oldest, roundTrip: now - oldest.outputAt,
            isSample: !dropped && now - oldest.reservedAt <= Self.maximumAge)
    }

    // A pending encode that gave nothing for 2 seconds: its session is replaced.
    public func hasSilentSession(at now: Duration) -> Bool {
        entries.contains { if case .pending(_, let at) = $0 { now - at >= Self.silentSession } else { false } }
    }

    // The view ended.
    public mutating func clear() {
        entries.removeAll()
    }
}

extension ViewLedger.State {
    fileprivate var reservedAt: Duration {
        switch self {
        case .pending(_, let at): at
        case .sent(let sent): sent.reservedAt
        }
    }

    fileprivate var pendingID: UInt64? {
        if case .pending(let reservation, _) = self { reservation.id } else { nil }
    }

    fileprivate var sent: ViewLedger.Sent? {
        if case .sent(let sent) = self { sent } else { nil }
    }
}
