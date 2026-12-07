import Dispatch
import Foundation
import Synchronization

// Moves isochronous TDs at their times, at user-initiated QoS as the vCPUs (ADR-0070, ADR-0099): it takes the
// controller's lock and reads guest memory, which a realtime thread must not.
final class IsochronousScheduler: Sendable {
    // One wake: the next target by the guest's counter, or nil to park until `wake`.
    private let service: @Sendable () -> Duration?
    private let guestClock: @Sendable () -> Duration
    // How the thread waits on `signal`: up to a time by the host's uptime, or with nil until a wake.
    private let wait: @Sendable (_ signal: DispatchSemaphore, _ limit: Duration?) -> Void
    private let signal = DispatchSemaphore(value: 0)
    private let exited = DispatchSemaphore(value: 0)
    private let state = Mutex(State())

    private struct State {
        var started = false
        var stopped = false
        // What the thread waits for by the guest's counter: nil while it parks or works out its next wait.
        var waitsUntil: Duration?
        var isWorking = false
    }

    init(
        guestClock: @escaping @Sendable () -> Duration,
        wait: @escaping @Sendable (_ signal: DispatchSemaphore, _ limit: Duration?) -> Void =
            IsochronousScheduler.wait(on:upTo:),
        service: @escaping @Sendable () -> Duration?
    ) {
        self.guestClock = guestClock
        self.wait = wait
        self.service = service
    }

    static func wait(on signal: DispatchSemaphore, upTo limit: Duration?) {
        guard let limit else { return signal.wait() }
        let nanoseconds = limit.components.seconds * 1_000_000_000 + limit.components.attoseconds / 1_000_000_000
        _ = signal.wait(timeout: .now() + .nanoseconds(Int(nanoseconds)))
    }

    // Starts the thread the first time an isochronous endpoint has work due at `target`, and wakes it after when it
    // waits for later.
    func wake(for target: Duration? = nil) {
        enum Action { case none, start, signal }
        let action = state.withLock { state -> Action in
            guard !state.stopped else { return .none }
            guard state.started else {
                state.started = true
                return .start
            }
            if !state.isWorking, let waitsUntil = state.waitsUntil, let target, target >= waitsUntil { return .none }
            return .signal
        }
        switch action {
        case .none:
            break
        case .start:
            let thread = Thread { [self] in run() }
            thread.name = "xHCI isochronous"
            thread.qualityOfService = .userInitiated
            thread.start()
        case .signal:
            signal.signal()
        }
    }

    // Returns once the thread ended, so that guest memory can go. Not with the controller's lock held.
    func stop() {
        let started = state.withLock { state in
            state.stopped = true
            return state.started
        }
        guard started else { return }
        signal.signal()
        exited.wait()
    }

    private func run() {
        var lastGuestTime: Duration?
        while !state.withLock({ $0.stopped }) {
            state.withLock { $0.isWorking = true }
            let next = service()
            state.withLock { state in
                state.waitsUntil = next
                state.isWorking = false
            }
            guard let next else {
                lastGuestTime = nil
                self.wait(signal, nil)
                continue
            }
            let now = guestClock()
            let left: Duration
            if now >= next {
                left = .zero
            } else if let lastGuestTime, lastGuestTime == now {
                // The machine holds the guest, whose counter stands still.
                left = XHCIController.heldRecheck
            } else {
                left = next - now
            }
            lastGuestTime = now
            if left > .zero {
                self.wait(signal, left)
            }
        }
        exited.signal()
    }
}
