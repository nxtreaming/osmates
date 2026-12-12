import Foundation
import Synchronization

// A clock that moves only when a test moves it, as the suspending clock stands still while the Mac sleeps (ADR-0109).
public final class ManualClock: Clock {
    public struct Instant: InstantProtocol {
        public var offset: Duration

        public init(offset: Duration) {
            self.offset = offset
        }

        public func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        public func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        public static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    private struct State {
        var now = Instant(offset: .zero)
        var looks = 0
        var sleepers: [UUID: (deadline: Instant, continuation: CheckedContinuation<Void, any Error>)] = [:]
        var sleeperWaits: [UUID: (deadline: Instant, continuation: CheckedContinuation<Void, Never>)] = [:]
    }

    private let state = Mutex(State())
    private let sleeperCount = CountWatch()

    public init() {}

    public var now: Instant {
        state.withLock { state in
            state.looks += 1
            return state.now
        }
    }

    // How often code read the time, so a test knows a poll looked at the clock after it moved.
    public var looks: Int {
        state.withLock { $0.looks }
    }

    public var minimumResolution: Duration { .zero }

    // How many sleeps wait for the clock to move, so a test moves it only once its waiter sleeps.
    public var sleepers: Int {
        state.withLock { $0.sleepers.count }
    }

    // Returns once `count` sleeps wait for the clock, looked at as they come and go: false only when the test's time
    // limit or its cancel ended the wait.
    public func untilSleepers(_ count: Int) async -> Bool {
        await sleeperCount.until { $0 == count }
    }

    // Returns once a sleep waits until `deadline`: a wait the test moves the clock past, told from an answer's bound
    // that comes and goes beside it. False only when the test's time limit or its cancel ended the wait.
    public func untilSleeper(dueAt deadline: Instant) async -> Bool {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let isThere = state.withLock { state in
                    guard !state.sleepers.values.contains(where: { $0.deadline == deadline }), !Task.isCancelled
                    else { return true }
                    state.sleeperWaits[id] = (deadline, continuation)
                    return false
                }
                if isThere { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.sleeperWaits.removeValue(forKey: id) }?.continuation.resume()
        }
        return state.withLock { $0.sleepers.values.contains { $0.deadline == deadline } }
    }

    public func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let (isDue, waits): (Bool?, [CheckedContinuation<Void, Never>]) = state.withLock { state in
                    if Task.isCancelled { return (nil, []) }
                    if deadline <= state.now { return (true, []) }
                    state.sleepers[id] = (deadline, continuation)
                    sleeperCount.set(state.sleepers.count)
                    let waits = state.sleeperWaits.filter { $0.value.deadline == deadline }
                    for wait in waits.keys {
                        state.sleeperWaits[wait] = nil
                    }
                    return (false, waits.values.map(\.continuation))
                }
                for wait in waits {
                    wait.resume()
                }
                switch isDue {
                case true?: continuation.resume()
                case nil: continuation.resume(throwing: CancellationError())
                case false?: break
                }
            }
        } onCancel: {
            state.withLock { state in
                defer { sleeperCount.set(state.sleepers.count) }
                return state.sleepers.removeValue(forKey: id)
            }?.continuation.resume(throwing: CancellationError())
        }
    }

    public func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now.advanced(by: duration)
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys {
                state.sleepers[id] = nil
            }
            sleeperCount.set(state.sleepers.count)
            return due.values.map(\.continuation)
        }
        for continuation in due {
            continuation.resume()
        }
    }
}
