import OSMatesApplication
import OSMatesDomain
import Synchronization

// The guest agent's side of programs' requests: the calls it queued for host/next, the answers and notices the host
// sent (ADR-0131).
public final class FakeHostCalls: Sendable {
    private struct State {
        var queued: [GuestHostCall] = []
        var answers: [(GuestHostCallID, GuestHostAnswer)] = []
        var notices: [GuestNotice] = []
        // In the order the host sent them: "notice", "next".
        var order: [String] = []
        var delivers = true
        var nextFailure: ServiceError?
        var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
        var lastWaiter = 0
    }

    private let state = Mutex(State())

    public init() {}

    public func queue(_ call: GuestHostCall) {
        wakeAll { $0.queued.append(call) }
    }

    public var answers: [(GuestHostCallID, GuestHostAnswer)] {
        state.withLock { $0.answers }
    }

    public var notices: [GuestNotice] {
        state.withLock { $0.notices }
    }

    public var order: [String] {
        state.withLock { $0.order }
    }

    public var delivers: Bool {
        get { state.withLock { $0.delivers } }
        set { state.withLock { $0.delivers = newValue } }
    }

    // The next host/next fails so, as a connection that closed.
    public func failNext(with error: ServiceError) {
        wakeAll { $0.nextFailure = error }
    }

    func next(waiting wait: Duration) async throws -> GuestHostCall? {
        let deadline = ContinuousClock.now + min(wait, .seconds(10))
        state.withLock { $0.order.append("next") }
        while true {
            let (call, failure): (GuestHostCall?, ServiceError?) = state.withLock { state in
                if let failure = state.nextFailure {
                    state.nextFailure = nil
                    return (nil, failure)
                }
                return (state.queued.isEmpty ? nil : state.queued.removeFirst(), nil)
            }
            if let failure { throw failure }
            if call != nil || ContinuousClock.now >= deadline { return call }
            try Task.checkCancellation()
            await change(until: deadline)
        }
    }

    // Without polling, as runs that tests leave going each hold a host/next.
    private func change(until deadline: ContinuousClock.Instant) async {
        let waiter = state.withLock { state in
            state.lastWaiter += 1
            return state.lastWaiter
        }
        let timer = Task { [weak self] in
            try? await Task.sleep(until: deadline)
            self?.wake(waiter)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isCancelled = Task.isCancelled
                let waits = state.withLock { state in
                    guard !isCancelled, state.queued.isEmpty, state.nextFailure == nil, ContinuousClock.now < deadline
                    else { return false }
                    state.waiters[waiter] = continuation
                    return true
                }
                if !waits { continuation.resume() }
            }
        } onCancel: {
            wake(waiter)
        }
        timer.cancel()
    }

    private func wake(_ waiter: Int) {
        state.withLock { $0.waiters.removeValue(forKey: waiter) }?.resume()
    }

    private func wakeAll(after change: (inout State) -> Void) {
        let waiters = state.withLock { state in
            change(&state)
            let waiters = state.waiters.values
            state.waiters = [:]
            return Array(waiters)
        }
        for waiter in waiters { waiter.resume() }
    }

    func answer(_ id: GuestHostCallID, _ answer: GuestHostAnswer) -> Bool {
        state.withLock { state in
            state.answers.append((id, answer))
            return state.delivers
        }
    }

    func notice(_ notice: GuestNotice) {
        state.withLock { state in
            state.notices.append(notice)
            state.order.append("notice")
        }
    }
}

extension FakeGuestAgent {
    public func nextHostCall(waiting wait: Duration) async throws -> GuestHostCall? {
        guard isConnected else { throw ServiceError.guestAgentUnavailable("The guest closed the connection.") }
        return try await hostCalls.next(waiting: wait)
    }

    public func answerHostCall(_ id: GuestHostCallID, _ answer: GuestHostAnswer) async throws -> Bool {
        hostCalls.answer(id, answer)
    }

    public func sendNotice(_ notice: GuestNotice) async throws {
        hostCalls.notice(notice)
    }
}
