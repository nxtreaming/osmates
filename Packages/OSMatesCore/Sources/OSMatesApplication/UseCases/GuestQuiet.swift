import Foundation
import OSMatesDomain

// When the guest's agent last answered and when the guest last wrote to its disks, on the suspending clock less the
// times the host held the guest, as a Windows stop counts (ADR-0060, ADR-0071). Frames are not progress: a console's
// cursor blinks every 200 ms.
struct GuestQuiet {
    typealias Instant = SuspendingClock.Instant

    private var startedAt: Instant
    private var lastAnswer: Instant?
    private var lastWrite: Instant?
    private var writes: UInt64?
    private(set) var answeredSinceStart = false
    private var holds: [(start: Instant, end: Instant?, reason: String)] = []
    // Of the holds that ended; unlike `holds`, it is never trimmed.
    private var heldBefore = Duration.zero
    // Why the worker's last attempt to connect to the agent failed.
    var problem: String?

    init(startedAt: Instant) {
        self.startedAt = startedAt
    }

    // The machine started, or the engine restarted it: the agent has to answer again.
    mutating func started(at instant: Instant) {
        startedAt = instant
        answeredSinceStart = false
    }

    mutating func heard(at instant: Instant) {
        if lastAnswer.map({ instant > $0 }) ?? true {
            lastAnswer = instant
        }
        if instant >= startedAt {
            answeredSinceStart = true
            problem = nil
        }
    }

    // A count that grows as the guest writes; nil where the engine does not know, which is no write.
    mutating func wrote(_ count: UInt64?, at instant: Instant) {
        guard let count else { return }
        if let writes, count != writes {
            lastWrite = instant
        }
        writes = count
    }

    // A reason while the host holds the guest, nil once it lets go; a new reason keeps the hold.
    mutating func hold(_ reason: String?, at instant: Instant) {
        let isHeld = holds.last.map { $0.end == nil } ?? false
        switch (reason, isHeld) {
        case (let reason?, true):
            holds[holds.count - 1].reason = reason
        case (let reason?, false):
            holds.append((instant, nil, reason))
        case (nil, true):
            holds[holds.count - 1].end = instant
            heldBefore += instant - holds[holds.count - 1].start
        case (nil, false):
            break
        }
        let oldest = [startedAt, lastAnswer, lastWrite].compactMap(\.self).min() ?? startedAt
        holds.removeAll { $0.end.map { $0 < oldest } ?? false }
    }

    var heldFor: String? {
        holds.last.flatMap { $0.end == nil ? $0.reason : nil }
    }

    // All the time the host held the guest, which only grows.
    func held(at instant: Instant) -> Duration {
        heldBefore + (holds.last.flatMap { $0.end == nil ? instant - $0.start : nil } ?? .zero)
    }

    // The time from `start` to `end` that the host did not hold the guest.
    func span(from start: Instant, to end: Instant) -> Duration {
        guard end > start else { return .zero }
        let held = holds.reduce(Duration.zero) { total, hold in
            let from = max(hold.start, start)
            let to = min(hold.end ?? end, end)
            return to > from ? total + (to - from) : total
        }
        return max(.zero, end - start - held)
    }

    func answered(since instant: Instant) -> Bool {
        lastAnswer.map { $0 >= instant } ?? false
    }

    // No answer and no write to its disks for `duration` since its start.
    func showsNothing(for duration: Duration, at now: Instant) -> Bool {
        let wrote = lastWrite.map { $0 >= startedAt } ?? false
        return !answeredSinceStart && !wrote && span(from: startedAt, to: now) >= duration
    }

    // Answering while no heartbeat has waited `window`, or the agent sent anything after the one that waits.
    func isAnswering(heartbeatSentAt sent: Instant?, window: Duration, at now: Instant) -> Bool {
        guard let sent else { return true }
        if let lastAnswer, lastAnswer >= sent { return true }
        return span(from: sent, to: now) < window
    }

    func silence(at now: Instant) -> GuestSilence {
        let answered = max(lastAnswer ?? startedAt, startedAt)
        let quiet = max(answered, lastWrite ?? answered)
        return GuestSilence(
            agentSilentFor: span(from: answered, to: now), sinceWrite: lastWrite.map { span(from: $0, to: now) },
            quietFor: span(from: quiet, to: now), answeredSinceStart: answeredSinceStart, held: heldFor,
            problem: problem)
    }
}
