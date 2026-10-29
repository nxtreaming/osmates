import Synchronization

// From each pause's start to its resume's end; the agent's reply deadlines leave it out (ADR-0053). On the suspending
// clock, as the channel counts (ADR-0109).
struct PausedTime: Sendable {
    private var since: SuspendingClock.Instant?
    private var ended = Duration.zero

    mutating func paused(at instant: SuspendingClock.Instant) {
        if since == nil {
            since = instant
        }
    }

    mutating func resumed(at instant: SuspendingClock.Instant) {
        guard let since else { return }
        ended += instant - since
        self.since = nil
    }

    func held(at instant: SuspendingClock.Instant) -> Duration {
        ended + (since.map { instant - $0 } ?? .zero)
    }
}

// Read by the agent's connection from its own threads.
final class PausedClock: Sendable {
    private let time = Mutex(PausedTime())

    func paused() {
        time.withLock { $0.paused(at: SuspendingClock.now) }
    }

    func resumed() {
        time.withLock { $0.resumed(at: SuspendingClock.now) }
    }

    var held: Duration {
        time.withLock { $0.held(at: SuspendingClock.now) }
    }
}
