import Foundation
import OSMatesDomain
import Synchronization

// The boundary between a view's input and its end: one lock over whether the view is open. A hand-off runs inside it
// only while the view is open and before the item's deadline, read once the lock is held; `close` takes the same lock,
// so a hand-off already under way submits before `close` returns and none submits after (ADR-0174).
//
// A lock, not an actor: the engine's input runs on the generic executor and Virtualization.framework's on the main
// actor, while the view ends on the runner's, so only a lock orders them the same way on both.
public final class ViewInputGate: Sendable {
    public enum Admission: Hashable, Sendable {
        case delivered
        case closed
        case expired
    }

    // When the worker opened the view, on its own clock; marks count from here.
    public let opened: ContinuousClock.Instant
    private let now: @Sendable () -> ContinuousClock.Instant
    private let open = Mutex(true)

    public init(
        opened: ContinuousClock.Instant = .now, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.opened = opened
        self.now = now
    }

    public var isOpen: Bool { open.withLock { $0 } }

    // The mark the worker writes: milliseconds since the view opened.
    public var mark: UInt64 {
        UInt64(max(0, ((now() - opened) / .milliseconds(1)).rounded(.down)))
    }

    // An item's deadline: the mark it names and 10 seconds, never later than 10 seconds after the person made it.
    public func deadline(after mark: UInt64) -> InputDeadline {
        InputDeadline(
            instant: opened + .milliseconds(Int64(clamping: mark)) + ViewInputAllowance.maximumAge, gate: self)
    }

    // The hand-off is the held-state change and the submission, synchronous, with nothing awaited inside.
    public func admit(before deadline: ContinuousClock.Instant, _ handOff: () throws -> Void) throws -> Admission {
        try open.withLock { (isOpen: inout Bool) throws -> Admission in
            guard isOpen else { return .closed }
            guard now() <= deadline else { return .expired }
            try handOff()
            return .delivered
        }
    }

    public func close() {
        open.withLock { $0 = false }
    }

    // The checks before the boundary, which only stop an item early.
    public func isLive(before deadline: ContinuousClock.Instant) -> Bool {
        isOpen && now() <= deadline
    }
}

// What each of a view's items carries down to where it reaches the machine.
public struct InputDeadline: Sendable {
    public let instant: ContinuousClock.Instant
    public let gate: ViewInputGate

    public func admit(_ handOff: () throws -> Void) throws -> ViewInputGate.Admission {
        try gate.admit(before: instant, handOff)
    }

    public var isLive: Bool { gate.isLive(before: instant) }
}
