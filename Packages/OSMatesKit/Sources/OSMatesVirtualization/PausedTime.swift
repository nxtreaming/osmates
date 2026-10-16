import Synchronization

// From each pause's start to its resume's end; the agent's reply deadlines leave it out (ADR-0053).
struct PausedTime: Sendable {
    private var since: ContinuousClock.Instant?
    private var ended = Duration.zero

    mutating func paused(at instant: ContinuousClock.Instant) {
        if since == nil {
            since = instant
        }
    }

    mutating func resumed(at instant: ContinuousClock.Instant) {
        guard let since else { return }
        ended += instant - since
        self.since = nil
    }

    func held(at instant: ContinuousClock.Instant) -> Duration {
        ended + (since.map { instant - $0 } ?? .zero)
    }
}

// Read by the agent's connection from its own threads.
final class PausedClock: Sendable {
    private let time = Mutex(PausedTime())

    func paused() {
        time.withLock { $0.paused(at: .now) }
    }

    func resumed() {
        time.withLock { $0.resumed(at: .now) }
    }

    var held: Duration {
        time.withLock { $0.held(at: .now) }
    }
}
