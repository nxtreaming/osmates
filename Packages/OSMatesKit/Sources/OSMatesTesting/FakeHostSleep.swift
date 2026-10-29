import OSMatesApplication
import Synchronization

// The Mac's sleep as a test drives it (ADR-0109).
public final class FakeHostSleep: HostSleep {
    public let events: AsyncStream<HostSleepEvent>
    private let continuation: AsyncStream<HostSleepEvent>.Continuation
    private let answers = Mutex(0)

    public init() {
        (events, continuation) = AsyncStream.makeStream(of: HostSleepEvent.self)
    }

    // How many sleeps the follower answered.
    public var readyCount: Int {
        answers.withLock { $0 }
    }

    // Returns once the follower answered; a second answer to the same sleep does nothing.
    public func sleep() async {
        await withCheckedContinuation { (answered: CheckedContinuation<Void, Never>) in
            let waiting = Locked<CheckedContinuation<Void, Never>?>(answered)
            continuation.yield(
                .willSleep { [weak self] in
                    guard let answered = waiting.withLock({ $0.take() }) else { return }
                    self?.answers.withLock { $0 += 1 }
                    answered.resume()
                })
        }
    }

    public func wake() {
        continuation.yield(.awake)
    }
}
