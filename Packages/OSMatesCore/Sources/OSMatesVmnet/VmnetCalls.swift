import Dispatch
import Foundation
import OSMatesDomain
import Synchronization
import XPC
import os
import vmnet

// Every vmnet call of a process, each with a limit, on a queue of their own and never on a Swift concurrency thread:
// vmnet documents no limit and no way to cancel a call, and on macOS 27.0 its sharing service can stop answering
// (ADR-0078).
public final class VmnetCalls: Sendable {
    public struct Timing: Sendable {
        // How old the unanswered call is before one call at a time tries again.
        public var probeAfter: Duration
        // Before the one retry of a call that failed at once with VMNET_FAILURE.
        public var retryDelay: Duration
        // At this many unanswered calls, every call fails without a probe until one of them answers.
        public var unansweredLimit: Int

        public init(
            probeAfter: Duration = .seconds(60), retryDelay: Duration = .seconds(1), unansweredLimit: Int = 4
        ) {
            self.probeAfter = probeAfter
            self.retryDelay = retryDelay
            self.unansweredLimit = unansweredLimit
        }
    }

    public static let process = VmnetCalls()
    // Each call's time, which the limits are checked against (ADR-0078).
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "vmnet")

    public static let createLimit = Duration.seconds(8)
    public static let startLimit = Duration.seconds(8)
    public static let stopLimit = Duration.seconds(5)

    private struct State {
        // The call that passed its limit, from when it was made, while no answer since says the service is back.
        var blocking: (operation: VmnetError.Operation, since: Duration)?
        var isProbing = false
        var unanswered = 0
    }

    private let queue = DispatchQueue(
        label: "com.osmates.vmnet.calls", qos: .userInitiated, attributes: .concurrent)
    private let state = Mutex(State())
    private let timing: Timing
    // Time since these calls were made on the clock their limits and waits count, which tests move.
    private let elapsed: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    init<C: Clock<Duration>>(timing: Timing = Timing(), clock: C = SuspendingClock()) {
        self.timing = timing
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
    }

    public func network(_ spec: NetworkSpec, within limit: Duration = createLimit) async throws(VmnetError)
        -> VmnetNetwork
    {
        let queue = queue
        return try await call(.createNetwork, within: limit) { answer in
            answer(Result { () throws(VmnetError) in try VmnetNetwork(spec: spec, releasingOn: queue) })
        }
    }

    public func network(serialization: xpc_object_t, within limit: Duration = createLimit) async throws(VmnetError)
        -> VmnetNetwork
    {
        let serialization = Serialization(object: serialization)
        let queue = queue
        return try await call(.deserialize, within: limit) { answer in
            answer(
                Result { () throws(VmnetError) in
                    try VmnetNetwork(serialization: serialization.object, releasingOn: queue)
                })
        }
    }

    // The interface's start block has run once this returns; one that comes late stops as it is let go.
    public func interface(
        on network: VmnetNetwork, offloads: VmnetInterface.Offloads = .checksumAndSegmentation,
        within limit: Duration = startLimit
    ) async throws(VmnetError) -> VmnetInterface {
        try await interface(on: network, offloads: offloads, within: limit, functions: .vmnet)
    }

    func interface(
        on network: VmnetNetwork, offloads: VmnetInterface.Offloads, within limit: Duration,
        functions: VmnetInterfaceFunctions
    ) async throws(VmnetError) -> VmnetInterface {
        try await call(.startInterface, within: limit) { answer in
            VmnetInterface.start(on: network, offloads: offloads, calls: self, functions: functions, answer: answer)
        }
    }

    // No caller waits for the stop, nor a deinit; `object`, the interface's network, lives until the stop answers or
    // passes its limit.
    func stop(
        keeping object: (any Sendable)?, within limit: Duration = stopLimit,
        _ body: @escaping @Sendable (_ answer: @escaping @Sendable (Result<Void, VmnetError>) -> Void) -> Void
    ) {
        Task {
            try? await call(.stopInterface, within: limit, body)
            withExtendedLifetime(object) {}
        }
    }

    // `body` runs on the calls' queue and answers once; a later answer goes to `late`.
    func call<Value: Sendable>(
        _ operation: VmnetError.Operation, within limit: Duration, late: @escaping @Sendable (Value) -> Void = { _ in },
        _ body: @escaping @Sendable (_ answer: @escaping @Sendable (Result<Value, VmnetError>) -> Void) -> Void
    ) async throws(VmnetError) -> Value {
        do {
            return try await attempt(operation, within: limit, late: late, body)
        } catch .refused(_, let status) where status == vmnet_return_t.VMNET_FAILURE.rawValue {
            try? await sleep(timing.retryDelay)
            return try await attempt(operation, within: limit, late: late, body)
        }
    }

    private func attempt<Value: Sendable>(
        _ operation: VmnetError.Operation, within limit: Duration, late: @escaping @Sendable (Value) -> Void,
        _ body: @escaping @Sendable (_ answer: @escaping @Sendable (Result<Value, VmnetError>) -> Void) -> Void
    ) async throws(VmnetError) -> Value {
        let isProbe = try admit(operation)
        let (started, elapsed, sleep, queue) = (elapsed(), elapsed, sleep, queue)
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<Value, VmnetError>, Never>) in
            let once = Once()
            let limitPassing = Task {
                guard (try? await sleep(limit)) != nil else { return }
                queue.async {
                    guard once.take() else { return }
                    self.passedLimit(operation, since: started, isProbe: isProbe)
                    continuation.resume(returning: .failure(.noAnswer(operation, after: limit)))
                }
            }
            queue.async {
                body { result in
                    if once.take() {
                        limitPassing.cancel()
                        self.answered(isProbe: isProbe)
                        Self.logger.notice(
                            "vmnet answered: \(operation.rawValue, privacy: .public) in \((elapsed() - started) / .milliseconds(1), format: .fixed(precision: 0), privacy: .public) ms"
                        )
                        continuation.resume(returning: result)
                    } else {
                        self.answeredLate()
                        if case .success(let value) = result {
                            late(value)
                        }
                    }
                }
            }
        }
        return try result.get()
    }

    // True when the call goes as the one probe of a service that did not answer.
    private func admit(_ operation: VmnetError.Operation) throws(VmnetError) -> Bool {
        let (timing, now) = (timing, elapsed())
        let admission: Result<Bool, VmnetError> = state.withLock { state in
            guard let blocking = state.blocking else { return .success(false) }
            let waited = now - blocking.since
            guard state.unanswered < timing.unansweredLimit, !state.isProbing, waited >= timing.probeAfter else {
                return .failure(.pending(operation, waited: waited))
            }
            state.isProbing = true
            return .success(true)
        }
        return try admission.get()
    }

    private func passedLimit(_ operation: VmnetError.Operation, since: Duration, isProbe: Bool) {
        state.withLock { state in
            state.unanswered += 1
            if isProbe {
                state.isProbing = false
                state.blocking = (operation, since)
            } else if state.blocking == nil {
                state.blocking = (operation, since)
            }
        }
    }

    // Any answer says the service is back.
    private func answered(isProbe: Bool) {
        state.withLock { state in
            state.blocking = nil
            if isProbe {
                state.isProbing = false
            }
        }
    }

    private func answeredLate() {
        state.withLock { state in
            state.unanswered -= 1
            state.blocking = nil
        }
    }
}

// Resumes a continuation once, from the answer or the timer, whichever comes first.
private final class Once: Sendable {
    private let taken = Mutex(false)

    func take() -> Bool {
        taken.withLock { taken in
            defer { taken = true }
            return !taken
        }
    }
}

// XPC objects are safe to use from any thread.
private struct Serialization: @unchecked Sendable {
    let object: xpc_object_t
}

// A started interface's handle, which only vmnet uses, from its own queue.
struct InterfaceReference: @unchecked Sendable {
    let reference: interface_ref
}
